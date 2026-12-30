import AVFoundation
import Foundation
import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(Photos)
import Photos
#endif
#if canImport(PhotosUI)
import PhotosUI
#endif
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Live Photo Selection & Pairing (macOS `.pvt` / same-stem + iOS `PHLivePhoto`)

/// Paired still-image and companion video representing a Live Photo pending upload.
public struct MumboLivePhotoSelection: Equatable, Sendable {
    public let stillURL: URL?
    public let videoURL: URL?
    public let stillData: Data?
    public let videoData: Data?
    public let videoMIMEType: String
    public let filename: String

    public init(
        stillURL: URL? = nil,
        videoURL: URL? = nil,
        stillData: Data? = nil,
        videoData: Data? = nil,
        videoMIMEType: String = "video/quicktime",
        filename: String
    ) {
        self.stillURL = stillURL
        self.videoURL = videoURL
        self.stillData = stillData
        self.videoData = videoData
        self.videoMIMEType = videoMIMEType
        self.filename = filename
    }
}

/// Pure, offline-testable pairing utilities for macOS `.pvt` Live Photo bundles and
/// same-stem still + `.mov`/`.mp4` selections (e.g. `IMG_1234.HEIC` + `IMG_1234.MOV`).
public enum MumboLivePhotoPairing {
    public static let videoExtensions: Set<String> = ["mov", "mp4", "qt"]
    public static let pvtExtension: String = "pvt"

    public static func isLivePhotoBundleURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == pvtExtension
    }

    public static func isCompanionVideoURL(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    public static func videoMIMEType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4":
            return "video/mp4"
        default:
            return "video/quicktime"
        }
    }

    public static func filenameStem(of url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }

    /// Inspects a `.pvt` bundle directory for matching still image and `.mov`/`.mp4` files.
    public static func parsePVTBundle(at url: URL) -> MumboLivePhotoSelection? {
        guard isLivePhotoBundleURL(url) else { return nil }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var stillURL: URL?
        var videoURL: URL?
        for item in contents {
            if isCompanionVideoURL(item) {
                videoURL = item
            } else if MumboPasteInspector.isImageFileURL(item) {
                stillURL = item
            }
        }
        guard let stillURL else { return nil }
        return MumboLivePhotoSelection(
            stillURL: stillURL,
            videoURL: videoURL,
            videoMIMEType: videoURL.map(videoMIMEType(for:)) ?? "video/quicktime",
            filename: stillURL.lastPathComponent
        )
    }

    /// Partitions a batch of selected file URLs into:
    /// - `livePhotos`: paired `.pvt` bundles or same-stem still + video pairs
    /// - `stillURLs`: standalone still images
    /// - `unpairedVideoURLs`: orphan videos without a matching still image
    public static func partitionSelections(
        _ urls: [URL]
    ) -> (livePhotos: [MumboLivePhotoSelection], stillURLs: [URL], unpairedVideoURLs: [URL]) {
        var livePhotos: [MumboLivePhotoSelection] = []
        var stillsByStem: [String: URL] = [:]
        var videosByStem: [String: URL] = [:]
        var stillOrder: [URL] = []
        var videoOrder: [URL] = []

        for url in urls {
            if isLivePhotoBundleURL(url) {
                if let parsed = parsePVTBundle(at: url) {
                    livePhotos.append(parsed)
                }
            } else if isCompanionVideoURL(url) {
                let stem = filenameStem(of: url)
                videosByStem[stem] = url
                videoOrder.append(url)
            } else {
                let stem = filenameStem(of: url)
                if stillsByStem[stem] == nil {
                    stillsByStem[stem] = url
                }
                stillOrder.append(url)
            }
        }

        var consumedStillStems = Set<String>()
        var consumedVideoStems = Set<String>()
        var standaloneStills: [URL] = []

        for url in stillOrder {
            let stem = filenameStem(of: url)
            if !consumedStillStems.contains(stem), let matchingVideo = videosByStem[stem] {
                consumedStillStems.insert(stem)
                consumedVideoStems.insert(stem)
                livePhotos.append(
                    MumboLivePhotoSelection(
                        stillURL: url,
                        videoURL: matchingVideo,
                        videoMIMEType: videoMIMEType(for: matchingVideo),
                        filename: url.lastPathComponent
                    )
                )
            } else {
                standaloneStills.append(url)
            }
        }

        let unpairedVideos = videoOrder.filter { !consumedVideoStems.contains(filenameStem(of: $0)) }
        return (livePhotos, standaloneStills, unpairedVideos)
    }
}

// MARK: - Live Photo Playback & Mute Policy (Voice-Call Aware)

/// Pure, offline-testable policy governing Live Photo playback mute defaults.
/// Never modifies or interrupts LiveKit `AudioManager` or microphone capture (`#578`).
public enum MumboLivePhotoPlaybackPolicy {
    /// Default mute state when starting inline Live Photo playback.
    /// Always muted during an active voice call, when deafened/output-muted,
    /// or during casual desktop hover previews.
    public static func defaultMuted(
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool,
        isHoverTriggered: Bool = true
    ) -> Bool {
        if isVoiceCallActive || isAudioOutputMuted || isHoverTriggered {
            return true
        }
        return false
    }
}

/// Offline-testable per-card Live Photo playback state machine.
public struct MumboLivePhotoPlaybackState: Equatable, Sendable {
    public private(set) var isPlaying: Bool = false
    public private(set) var isMuted: Bool = true
    public private(set) var hasExplicitUserUnmute: Bool = false

    public init(isPlaying: Bool = false, isMuted: Bool = true, hasExplicitUserUnmute: Bool = false) {
        self.isPlaying = isPlaying
        self.isMuted = isMuted
        self.hasExplicitUserUnmute = hasExplicitUserUnmute
    }

    public mutating func beginPlayback(
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool,
        isHoverTriggered: Bool = true
    ) {
        isPlaying = true
        let mustDefaultMute = MumboLivePhotoPlaybackPolicy.defaultMuted(
            isVoiceCallActive: isVoiceCallActive,
            isAudioOutputMuted: isAudioOutputMuted,
            isHoverTriggered: isHoverTriggered
        )
        isMuted = mustDefaultMute ? !hasExplicitUserUnmute : false
    }

    public mutating func endPlayback() {
        isPlaying = false
        hasExplicitUserUnmute = false
        isMuted = true
    }

    public mutating func toggleAudio() {
        isMuted.toggle()
        hasExplicitUserUnmute = !isMuted
    }
}

// MARK: - Companion Video Metadata Sanitization (Location / GPS Scrubbing)

public enum MumboLivePhotoSanitizeError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedMIMEType
    case exceedsSizeLimit(maxBytes: Int, actualBytes: Int)
    case durationTooLong(maxMs: Int, actualMs: Int)
    case exportFailed

    public var errorDescription: String? {
        switch self {
        case .unsupportedMIMEType:
            return "Live Photo companion video format is not supported."
        case let .exceedsSizeLimit(maxBytes, _):
            let maxMB = max(1, maxBytes / (1024 * 1024))
            return "Live Photo video exceeds the \(maxMB) MB limit."
        case let .durationTooLong(maxMs, _):
            let maxSec = maxMs / 1000
            return "Live Photo video exceeds the \(maxSec) s duration limit."
        case .exportFailed:
            return "Could not prepare Live Photo video for upload."
        }
    }
}

public struct MumboSanitizedLiveVideo: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let durationMs: Int

    public init(data: Data, mimeType: String, durationMs: Int) {
        self.data = data
        self.mimeType = mimeType
        self.durationMs = durationMs
    }
}

/// Strips GPS / ISO-6709 / QuickTime `udta` / `meta` location metadata from Live Photo
/// companion videos and validates duration (`<= 6_000 ms`) and size (`<= 15 MiB`) strictly
/// off the main thread using `AVFoundation`. Writes temporary files with `0700`/`0600`
/// permissions and cleans them up deterministically.
public enum MumboLivePhotoVideoSanitizer {
    public static func sanitizeOffMainThread(
        fileURL: URL,
        mimeType: String = "video/quicktime",
        maxBytes: Int = MumboAttachmentUploadLimits.maxLiveVideoBytes,
        maxDurationMs: Int = MumboAttachmentUploadLimits.maxLiveVideoDurationMs
    ) async throws -> MumboSanitizedLiveVideo {
        let normalizedMIME = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard MumboAttachmentUploadLimits.allowedLiveVideoMIMETypes.contains(normalizedMIME) else {
            throw MumboLivePhotoSanitizeError.unsupportedMIMEType
        }

        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(duration)
        if durationSeconds.isFinite && durationSeconds > 0 {
            let durationMs = Int((durationSeconds * 1000.0).rounded())
            if durationMs > maxDurationMs {
                throw MumboLivePhotoSanitizeError.durationTooLong(maxMs: maxDurationMs, actualMs: durationMs)
            }
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mumbo-live-san-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let outputFileType: AVFileType = normalizedMIME == "video/mp4" ? .mp4 : .mov
        let outputExt = normalizedMIME == "video/mp4" ? "mp4" : "mov"
        let outputURL = tempDir.appendingPathComponent("sanitized.\(outputExt)")

        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw MumboLivePhotoSanitizeError.exportFailed
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = outputFileType
        exportSession.metadata = []
        exportSession.metadataItemFilter = .forSharing()
        exportSession.shouldOptimizeForNetworkUse = true

        await exportSession.export()
        guard exportSession.status == .completed, fm.fileExists(atPath: outputURL.path) else {
            throw MumboLivePhotoSanitizeError.exportFailed
        }

        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
        let data = try Data(contentsOf: outputURL)
        if data.count > maxBytes {
            throw MumboLivePhotoSanitizeError.exceedsSizeLimit(maxBytes: maxBytes, actualBytes: data.count)
        }
        let finalDurationMs = (durationSeconds.isFinite && durationSeconds > 0)
            ? Int((durationSeconds * 1000.0).rounded())
            : 0
        return MumboSanitizedLiveVideo(
            data: data,
            mimeType: normalizedMIME,
            durationMs: finalDurationMs
        )
    }

    public static func sanitizeOffMainThread(
        data: Data,
        mimeType: String = "video/quicktime",
        maxBytes: Int = MumboAttachmentUploadLimits.maxLiveVideoBytes,
        maxDurationMs: Int = MumboAttachmentUploadLimits.maxLiveVideoDurationMs
    ) async throws -> MumboSanitizedLiveVideo {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mumbo-live-in-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }
        let ext = mimeType.lowercased() == "video/mp4" ? "mp4" : "mov"
        let inputURL = tempDir.appendingPathComponent("input.\(ext)")
        try data.write(to: inputURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inputURL.path)
        return try await sanitizeOffMainThread(
            fileURL: inputURL,
            mimeType: mimeType,
            maxBytes: maxBytes,
            maxDurationMs: maxDurationMs
        )
    }
}

// MARK: - Translucent LIVE / HDR Badges, Audio Toggle & Expired Placeholder

/// Translucent frosted `LIVE` capsule matching `IMessagePhotoStackMetrics` and WCAG AA `>= 4.5:1`.
public struct MumboLiveBadgePill: View {
    public var isPlaying: Bool = false
    public var isCompact: Bool = false

    public init(isPlaying: Bool = false, isCompact: Bool = false) {
        self.isPlaying = isPlaying
        self.isCompact = isCompact
    }

    public var body: some View {
        HStack(spacing: isCompact ? 3 : 3.5) {
            Image(systemName: isPlaying ? "livephoto.play" : "livephoto")
                .font(.system(size: isCompact ? 9 : 10, weight: .semibold))
                .foregroundStyle(.white)
            Text("LIVE")
                .font(.system(size: isCompact ? 9 : 10, weight: .bold, design: .rounded))
                .tracking(0.3)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, isCompact ? 6 : 7.5)
        .padding(.vertical, isCompact ? 2.5 : 3.5)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.56), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
        .accessibilityHidden(true)
    }
}

/// Subtle translucent frosted `HDR` capsule with crisp high contrast in both Light and Dark themes.
public struct MumboHDRBadgePill: View {
    public var isCompact: Bool = false

    public init(isCompact: Bool = false) {
        self.isCompact = isCompact
    }

    public var body: some View {
        Text("HDR")
            .font(.system(size: isCompact ? 8.5 : 9.5, weight: .bold, design: .rounded))
            .tracking(0.4)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, isCompact ? 5.5 : 6.5)
            .padding(.vertical, isCompact ? 2.5 : 3.5)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.56), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
            .accessibilityHidden(true)
    }
}

/// Explicit speaker/mute toggle capsule displayed while a Live Photo is playing.
public struct MumboLiveAudioToggleButton: View {
    public let isMuted: Bool
    public let isCompact: Bool
    public let action: () -> Void

    public init(isMuted: Bool, isCompact: Bool = false, action: @escaping () -> Void) {
        self.isMuted = isMuted
        self.isCompact = isCompact
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: isCompact ? 9.5 : 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: isCompact ? 22 : 26, height: isCompact ? 22 : 26)
                .background(.ultraThinMaterial, in: Circle())
                .background(Color.black.opacity(0.58), in: Circle())
                .overlay(
                    Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.26), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .help(isMuted ? String(localized: "Unmute Live Photo") : String(localized: "Mute Live Photo"))
        .accessibilityLabel(isMuted ? String(localized: "Unmute Live Photo") : String(localized: "Mute Live Photo"))
    }
}

/// Calm, muted expired-media placeholder card shown on HTTP `410 Gone` (`attachment_expired`).
/// Never shows a broken image icon, Retry CTA, or error toast.
public struct MumboExpiredMediaPlaceholderView: View {
    public let retentionPolicy: MumboRetentionPolicy?
    public var isCompact: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    public init(retentionPolicy: MumboRetentionPolicy? = nil, isCompact: Bool = false) {
        self.retentionPolicy = retentionPolicy
        self.isCompact = isCompact
    }

    private var iconColor: Color {
        colorScheme == .light
            ? Color(red: 0.34, green: 0.36, blue: 0.41)
            : Color(red: 0.74, green: 0.77, blue: 0.82)
    }

    private var titleColor: Color {
        colorScheme == .light
            ? Color(red: 0.22, green: 0.24, blue: 0.28)
            : Color(red: 0.86, green: 0.88, blue: 0.92)
    }

    private var captionColor: Color {
        colorScheme == .light
            ? Color(red: 0.36, green: 0.38, blue: 0.43)
            : Color(red: 0.68, green: 0.71, blue: 0.77)
    }

    private var cardBackground: Color {
        colorScheme == .light
            ? Color(red: 0.94, green: 0.95, blue: 0.96)
            : Color(red: 0.16, green: 0.17, blue: 0.19)
    }

    public var body: some View {
        VStack(spacing: isCompact ? 4 : 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: isCompact ? 18 : 22, weight: .regular))
                .foregroundStyle(iconColor)
            Text("Media expired")
                .font(isCompact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .foregroundStyle(titleColor)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if !isCompact, let retentionPolicy {
                Text("Retention: \(retentionPolicy.attachmentRetentionDays)d")
                    .font(.caption2)
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
            }
        }
        .padding(isCompact ? 8 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cardBackground)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Media expired"))
    }
}

// MARK: - Scoped 0600 Live Video Temp File Manager

/// Writes and tracks temporary `0600` Live Photo companion video files inside a `0700`
/// directory so playback cleanup is deterministic on disappear, channel switch, or deinit.
public final class MumboLiveVideoTempStore: @unchecked Sendable {
    public static let shared = MumboLiveVideoTempStore()

    private let lock = NSLock()
    private var directoryURL: URL?
    private var activeFiles: [String: URL] = [:]

    public init() {}

    deinit {
        cleanupAll()
    }

    public func writeVideo(data: Data, attachmentID: String, mimeType: String?) throws -> URL {
        let fm = FileManager.default
        let ext = MumboImageCompressor.fileExtension(forMIMEType: mimeType)
        let safeExt = (ext == "mp4" || ext == "mov") ? ext : "mov"
        let safeID = attachmentID.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")

        lock.lock()
        let dir: URL
        if let existing = directoryURL, fm.fileExists(atPath: existing.path) {
            dir = existing
        } else {
            let newDir = fm.temporaryDirectory.appendingPathComponent("mumbo-live-\(UUID().uuidString.lowercased())", isDirectory: true)
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directoryURL = newDir
            dir = newDir
        }
        let previous = activeFiles[attachmentID]
        let fileURL = dir.appendingPathComponent("\(safeID)-\(UUID().uuidString.lowercased()).\(safeExt)")
        lock.unlock()

        try data.write(to: fileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

        lock.lock()
        activeFiles[attachmentID] = fileURL
        lock.unlock()
        if let previous, previous != fileURL {
            try? fm.removeItem(at: previous)
        }
        return fileURL
    }

    public func removeVideo(for attachmentID: String) {
        lock.lock()
        let url = activeFiles.removeValue(forKey: attachmentID)
        lock.unlock()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func cleanupAll() {
        lock.lock()
        let dir = directoryURL
        let files = Array(activeFiles.values)
        directoryURL = nil
        activeFiles.removeAll()
        lock.unlock()
        let fm = FileManager.default
        for url in files {
            try? fm.removeItem(at: url)
        }
        if let dir {
            try? fm.removeItem(at: dir)
        }
    }
}

// MARK: - Native Inline Live Photo Video Player (AVPlayerLayer, #554-safe teardown)

/// Deterministic lifecycle state tracker for inline Live Photo `AVPlayer` hosts,
/// ensuring offscreen scroll recycling, backgrounding, and dismantle pause playback
/// and release observers cleanly.
public enum MumboInlineLiveVideoLifecyclePhase: String, Equatable, Sendable {
    case idle
    case playing
    case pausedOffscreen
    case tornDown
}

public struct MumboInlineLiveVideoLifecycleTracker: Equatable, Sendable {
    public private(set) var phase: MumboInlineLiveVideoLifecyclePhase = .idle
    public private(set) var activeURL: URL?
    public private(set) var hasPlayer: Bool = false
    public private(set) var hasLoopObserver: Bool = false
    public private(set) var isAttachedToWindow: Bool = true
    public private(set) var isActive: Bool = true
    public private(set) var isAppInBackground: Bool = false

    public init() {}

    public var shouldPlay: Bool {
        isActive && isAttachedToWindow && !isAppInBackground && activeURL != nil
    }

    public mutating func markConfigured(url: URL, isActive: Bool) {
        self.activeURL = url
        self.isActive = isActive
        self.hasPlayer = true
        if shouldPlay {
            self.hasLoopObserver = true
            self.phase = .playing
        } else {
            self.hasLoopObserver = false
            self.phase = .pausedOffscreen
        }
    }

    public mutating func setActive(_ active: Bool) {
        self.isActive = active
        reconcilePlaybackPhase()
    }

    public mutating func setWindowAttached(_ attached: Bool) {
        self.isAttachedToWindow = attached
        reconcilePlaybackPhase()
    }

    public mutating func setAppInBackground(_ background: Bool) {
        self.isAppInBackground = background
        reconcilePlaybackPhase()
    }

    public mutating func markTornDown() {
        self.activeURL = nil
        self.hasPlayer = false
        self.hasLoopObserver = false
        self.phase = .tornDown
    }

    private mutating func reconcilePlaybackPhase() {
        guard hasPlayer, activeURL != nil else {
            return
        }
        if shouldPlay {
            hasLoopObserver = true
            phase = .playing
        } else {
            hasLoopObserver = false
            phase = .pausedOffscreen
        }
    }
}

#if os(macOS)
public struct MumboInlineLiveVideoPlayerView: NSViewRepresentable {
    public let fileURL: URL
    public let isMuted: Bool
    public let videoGravity: AVLayerVideoGravity
    public let isActive: Bool

    public init(
        fileURL: URL,
        isMuted: Bool,
        videoGravity: AVLayerVideoGravity = .resizeAspectFill,
        isActive: Bool = true
    ) {
        self.fileURL = fileURL
        self.isMuted = isMuted
        self.videoGravity = videoGravity
        self.isActive = isActive
    }

    public func makeNSView(context: Context) -> LiveVideoHostNSView {
        let view = LiveVideoHostNSView()
        view.configure(url: fileURL, isMuted: isMuted, gravity: videoGravity, isActive: isActive)
        return view
    }

    public func updateNSView(_ nsView: LiveVideoHostNSView, context: Context) {
        nsView.configure(url: fileURL, isMuted: isMuted, gravity: videoGravity, isActive: isActive)
    }

    public static func dismantleNSView(_ nsView: LiveVideoHostNSView, coordinator: ()) {
        nsView.teardown()
    }

    public final class LiveVideoHostNSView: NSView {
        private let playerLayer = AVPlayerLayer()
        private var player: AVPlayer?
        private var currentURL: URL?
        private var loopObserver: NSObjectProtocol?
        private(set) var lifecycle = MumboInlineLiveVideoLifecycleTracker()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.addSublayer(playerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .ui,
                message: "LiveVideoHostNSView does not support NSCoder decoding."
            )
            return nil
        }

        deinit {
            teardown()
        }

        public override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            lifecycle.setWindowAttached(window != nil)
            applyPlaybackState()
        }

        func configure(url: URL, isMuted: Bool, gravity: AVLayerVideoGravity, isActive: Bool = true) {
            playerLayer.videoGravity = gravity
            if currentURL != url {
                teardown()
                currentURL = url
                let item = AVPlayerItem(url: url)
                let newPlayer = AVPlayer(playerItem: item)
                newPlayer.isMuted = isMuted
                newPlayer.actionAtItemEnd = .none
                playerLayer.player = newPlayer
                player = newPlayer
                lifecycle.setWindowAttached(window != nil)
                lifecycle.markConfigured(url: url, isActive: isActive)
                applyPlaybackState()
            } else {
                player?.isMuted = isMuted
                lifecycle.setActive(isActive)
                applyPlaybackState()
            }
        }

        private func applyPlaybackState() {
            guard let player else { return }
            if lifecycle.shouldPlay {
                if loopObserver == nil, let item = player.currentItem {
                    loopObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: item,
                        queue: .main
                    ) { [weak player] _ in
                        player?.seek(to: .zero)
                        player?.play()
                    }
                }
                player.play()
            } else {
                if let loopObserver {
                    NotificationCenter.default.removeObserver(loopObserver)
                    self.loopObserver = nil
                }
                player.pause()
            }
        }

        func teardown() {
            if let loopObserver {
                NotificationCenter.default.removeObserver(loopObserver)
                self.loopObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            playerLayer.player = nil
            player = nil
            currentURL = nil
            lifecycle.markTornDown()
        }
    }
}
#elseif os(iOS)
public struct MumboInlineLiveVideoPlayerView: UIViewRepresentable {
    public let fileURL: URL
    public let isMuted: Bool
    public let videoGravity: AVLayerVideoGravity
    public let isActive: Bool

    public init(
        fileURL: URL,
        isMuted: Bool,
        videoGravity: AVLayerVideoGravity = .resizeAspectFill,
        isActive: Bool = true
    ) {
        self.fileURL = fileURL
        self.isMuted = isMuted
        self.videoGravity = videoGravity
        self.isActive = isActive
    }

    public func makeUIView(context: Context) -> LiveVideoHostUIView {
        let view = LiveVideoHostUIView()
        view.configure(url: fileURL, isMuted: isMuted, gravity: videoGravity, isActive: isActive)
        return view
    }

    public func updateUIView(_ uiView: LiveVideoHostUIView, context: Context) {
        uiView.configure(url: fileURL, isMuted: isMuted, gravity: videoGravity, isActive: isActive)
    }

    public static func dismantleUIView(_ uiView: LiveVideoHostUIView, coordinator: ()) {
        uiView.teardown()
    }

    public final class LiveVideoHostUIView: UIView {
        override public class var layerClass: AnyClass { AVPlayerLayer.self }
        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var player: AVPlayer?
        private var currentURL: URL?
        private var loopObserver: NSObjectProtocol?
        private var backgroundObserver: NSObjectProtocol?
        private var foregroundObserver: NSObjectProtocol?
        private(set) var lifecycle = MumboInlineLiveVideoLifecycleTracker()

        override init(frame: CGRect) {
            super.init(frame: frame)
            registerAppLifecycleObservers()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .ui,
                message: "LiveVideoHostUIView does not support NSCoder decoding."
            )
            return nil
        }

        deinit {
            removeAppLifecycleObservers()
            teardown()
        }

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            lifecycle.setWindowAttached(window != nil)
            applyPlaybackState()
        }

        private func registerAppLifecycleObservers() {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.lifecycle.setAppInBackground(true)
                    self?.applyPlaybackState()
                }
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.lifecycle.setAppInBackground(false)
                    self?.applyPlaybackState()
                }
            }
        }

        private func removeAppLifecycleObservers() {
            if let backgroundObserver {
                NotificationCenter.default.removeObserver(backgroundObserver)
                self.backgroundObserver = nil
            }
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
                self.foregroundObserver = nil
            }
        }

        func configure(url: URL, isMuted: Bool, gravity: AVLayerVideoGravity, isActive: Bool = true) {
            playerLayer.videoGravity = gravity
            if currentURL != url {
                teardown()
                currentURL = url
                let item = AVPlayerItem(url: url)
                let newPlayer = AVPlayer(playerItem: item)
                newPlayer.isMuted = isMuted
                newPlayer.actionAtItemEnd = .none
                playerLayer.player = newPlayer
                player = newPlayer
                lifecycle.setWindowAttached(window != nil)
                lifecycle.markConfigured(url: url, isActive: isActive)
                applyPlaybackState()
            } else {
                player?.isMuted = isMuted
                lifecycle.setActive(isActive)
                applyPlaybackState()
            }
        }

        private func applyPlaybackState() {
            guard let player else { return }
            if lifecycle.shouldPlay {
                if loopObserver == nil, let item = player.currentItem {
                    loopObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: item,
                        queue: .main
                    ) { [weak player] _ in
                        player?.seek(to: .zero)
                        player?.play()
                    }
                }
                player.play()
            } else {
                if let loopObserver {
                    NotificationCenter.default.removeObserver(loopObserver)
                    self.loopObserver = nil
                }
                player.pause()
            }
        }

        func teardown() {
            if let loopObserver {
                NotificationCenter.default.removeObserver(loopObserver)
                self.loopObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            playerLayer.player = nil
            player = nil
            currentURL = nil
            lifecycle.markTornDown()
        }
    }
}
#endif

// MARK: - Fullscreen HDR + Live Photo Viewer Overlay

/// Fullscreen sheet/cover presenting an HDR still image with `.allowedDynamicRange(.high)`
/// and Live Photo companion video playback, explicit audio toggle, Escape/Space close,
/// and deterministic `0600` temp file cleanup on dismiss.
public struct MumboLivePhotoFullscreenOverlay: View {
    public let attachment: MumboAttachment
    public let stillImage: PlatformImage?
    public let isVoiceCallActive: Bool
    public let isAudioOutputMuted: Bool
    public let loadLiveVideo: (() async throws -> Data)?
    public let onDismiss: () -> Void

    @State private var videoURL: URL?
    @State private var isLoadingVideo: Bool = false
    @State private var loadError: String?
    @State private var playbackState = MumboLivePhotoPlaybackState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        attachment: MumboAttachment,
        stillImage: PlatformImage?,
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool,
        loadLiveVideo: (() async throws -> Data)?,
        onDismiss: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.stillImage = stillImage
        self.isVoiceCallActive = isVoiceCallActive
        self.isAudioOutputMuted = isAudioOutputMuted
        self.loadLiveVideo = loadLiveVideo
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let videoURL, playbackState.isPlaying {
                MumboInlineLiveVideoPlayerView(
                    fileURL: videoURL,
                    isMuted: playbackState.isMuted,
                    videoGravity: .resizeAspect
                )
                .ignoresSafeArea()
                .transition(reduceMotion ? .opacity : .opacity)
            } else if let stillImage {
                Image(platformImage: stillImage)
                    .resizable()
                    .allowedDynamicRange(attachment.isHDREnabled ? .high : .standard)
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
            } else {
                ProgressView()
                    .tint(.white)
            }

            if isLoadingVideo {
                VStack {
                    Spacer()
                    ProgressView()
                        .tint(.white)
                        .padding(.bottom, 54)
                }
            }

            if let loadError {
                VStack {
                    Spacer()
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.bottom, 48)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            HStack(spacing: 6) {
                if attachment.isLivePhoto {
                    MumboLiveBadgePill(isPlaying: playbackState.isPlaying)
                }
                if attachment.isHDREnabled {
                    MumboHDRBadgePill()
                }
            }
            .padding(16)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                if videoURL != nil {
                    MumboLiveAudioToggleButton(isMuted: playbackState.isMuted, isCompact: false) {
                        playbackState.toggleAudio()
                    }
                }
                Button(action: closeAndCleanup) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.black.opacity(0.58), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(String(localized: "Close"))
            }
            .padding(16)
        }
        .frame(minWidth: 420, minHeight: 340)
        #if os(macOS)
        .onKeyPress(.space) {
            closeAndCleanup()
            return .handled
        }
        .onKeyPress(.escape) {
            closeAndCleanup()
            return .handled
        }
        #endif
        .task(id: attachment.id) {
            await loadVideoAndPlay()
        }
        .onDisappear {
            MumboLiveVideoTempStore.shared.removeVideo(for: attachment.id)
        }
    }

    private func loadVideoAndPlay() async {
        guard attachment.isLivePhoto, let loadLiveVideo else { return }
        isLoadingVideo = true
        loadError = nil
        do {
            let data = try await loadLiveVideo()
            guard !Task.isCancelled else { return }
            let url = try MumboLiveVideoTempStore.shared.writeVideo(
                data: data,
                attachmentID: attachment.id,
                mimeType: attachment.liveVideoMIMEType
            )
            videoURL = url
            playbackState.beginPlayback(
                isVoiceCallActive: isVoiceCallActive,
                isAudioOutputMuted: isAudioOutputMuted,
                isHoverTriggered: false
            )
        } catch let error as MumboAPIError where error.isAttachmentExpired {
            loadError = String(localized: "Media expired")
        } catch {
            loadError = String(localized: "Could not load Live Photo video")
        }
        isLoadingVideo = false
    }

    private func closeAndCleanup() {
        playbackState.endPlayback()
        MumboLiveVideoTempStore.shared.removeVideo(for: attachment.id)
        onDismiss()
    }
}
