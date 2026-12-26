import CoreGraphics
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

// MARK: - Off-Main-Thread Avatar Crop, Resize & Compression

public enum MumboAvatarCompressor {
    /// Resizes, optionally center-crops to a square, strips metadata, normalizes EXIF
    /// orientation, and compresses an avatar image strictly off the main thread.
    public static func compressOffMainThread(
        data: Data,
        filename: String = "avatar.jpg",
        cropToSquare: Bool = true,
        maxDimension: Int = MumboProfileLimits.maxAvatarDimension,
        maxBytes: Int = MumboProfileLimits.defaultMaxAvatarBytes,
        quality: Double = 0.85
    ) async throws -> MumboCompressedImage {
        try await Task.detached(priority: .userInitiated) {
            try compressSync(
                data: data,
                filename: filename,
                cropToSquare: cropToSquare,
                maxDimension: maxDimension,
                maxBytes: maxBytes,
                quality: quality
            )
        }.value
    }

    public static func compressSync(
        data: Data,
        filename: String = "avatar.jpg",
        cropToSquare: Bool = true,
        maxDimension: Int = MumboProfileLimits.maxAvatarDimension,
        maxBytes: Int = MumboProfileLimits.defaultMaxAvatarBytes,
        quality: Double = 0.85
    ) throws -> MumboCompressedImage {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw MumboImageCompressionError.invalidImageData
        }

        let boundedMaxDim = max(64, min(1024, maxDimension))
        // Decode with orientation applied first so square crop matches visual framing.
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: cropToSquare ? boundedMaxDim * 2 : boundedMaxDim,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw MumboImageCompressionError.invalidImageData
        }

        let targetImage: CGImage
        if cropToSquare && decoded.width != decoded.height {
            let side = min(decoded.width, decoded.height)
            let originX = (decoded.width - side) / 2
            let originY = (decoded.height - side) / 2
            let cropRect = CGRect(x: originX, y: originY, width: side, height: side)
            guard let cropped = decoded.cropping(to: cropRect) else {
                throw MumboImageCompressionError.encodingFailed
            }
            if side > boundedMaxDim {
                targetImage = try downscale(image: cropped, maxDimension: boundedMaxDim)
            } else {
                targetImage = cropped
            }
        } else if max(decoded.width, decoded.height) > boundedMaxDim {
            targetImage = try downscale(image: decoded, maxDimension: boundedMaxDim)
        } else {
            targetImage = decoded
        }

        var candidateQuality = min(0.95, max(0.35, quality))
        var encoded: Data?
        for _ in 0..<5 {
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
            CGImageDestinationAddImage(destination, targetImage, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw MumboImageCompressionError.encodingFailed
            }
            let outData = output as Data
            encoded = outData
            if outData.count <= maxBytes {
                break
            }
            candidateQuality = max(0.35, candidateQuality - 0.12)
        }

        guard let finalData = encoded else {
            throw MumboImageCompressionError.encodingFailed
        }
        if finalData.count > maxBytes {
            throw MumboImageCompressionError.exceedsSizeLimit(maxBytes: maxBytes, actualBytes: finalData.count)
        }

        let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let safeStem = base
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "/", with: "_")
        let finalName = "\(safeStem.isEmpty ? "avatar" : safeStem).jpg"

        return MumboCompressedImage(
            data: finalData,
            mimeType: "image/jpeg",
            filename: finalName,
            width: targetImage.width,
            height: targetImage.height
        )
    }

    private static func downscale(image: CGImage, maxDimension: Int) throws -> CGImage {
        let width = image.width
        let height = image.height
        let scale = Double(maxDimension) / Double(max(width, height))
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw MumboImageCompressionError.encodingFailed
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = ctx.makeImage() else {
            throw MumboImageCompressionError.encodingFailed
        }
        return scaled
    }
}

// MARK: - Batched Off-Main-Thread Avatar Decode Cache

/// Actor that decodes avatar images strictly off the main thread in bounded concurrent batches
/// and caches decoded `CGImage` bitmaps keyed by a length-prefixed SHA-256 digest over
/// `(serverKey, identity, userID, versionKey, maxPixelSize)`.
public actor MumboAvatarDecodeBatcher {
    public static let shared = MumboAvatarDecodeBatcher()

    private let maxCachedEntries: Int
    private let maxConcurrentDecodes: Int
    private var activeDecodeCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var accessCounter: UInt64 = 0
    private var scopeGeneration: UInt64 = 0
    private var activeScopeKey: String?
    private var decodedCache: [String: (image: CGImage, lastAccess: UInt64)] = [:]
    private var inFlightTasks: [String: Task<CGImage?, Never>] = [:]

    public init(maxCachedEntries: Int = 128, maxConcurrentDecodes: Int = 4) {
        self.maxCachedEntries = max(16, maxCachedEntries)
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
    }

    public static func scopedCacheKey(
        serverKey: String,
        identity: String,
        userID: String,
        versionKey: String?,
        maxPixelSize: Int
    ) -> String {
        MumboAvatarCache.scopedDecodeDigest(
            serverKey: serverKey,
            identity: identity,
            targetUserID: userID,
            versionKey: versionKey,
            maxPixelSize: maxPixelSize
        )
    }

    /// Synchronizes the batcher with the active `(serverKey, identity)` scope.
    /// Clears all cached bitmaps and cancels in-flight decodes when the scope changes.
    public func syncScope(serverKey: String, identity: String) {
        let nextScope = "\(serverKey.utf8.count):\(serverKey)|\(identity.utf8.count):\(identity)"
        if activeScopeKey != nextScope {
            clearAll()
            activeScopeKey = nextScope
        }
    }

    public func currentScopeGeneration() -> UInt64 {
        scopeGeneration
    }

    public func decode(
        data: Data,
        serverKey: String,
        identity: String,
        userID: String,
        versionKey: String? = nil,
        maxPixelSize: Int = 160
    ) async -> CGImage? {
        syncScope(serverKey: serverKey, identity: identity)
        let fullKey = Self.scopedCacheKey(
            serverKey: serverKey,
            identity: identity,
            userID: userID,
            versionKey: versionKey,
            maxPixelSize: maxPixelSize
        )
        return await decodeWithFullKey(data: data, fullKey: fullKey, maxPixelSize: maxPixelSize)
    }

    public func decode(
        data: Data,
        cacheKey: String,
        maxPixelSize: Int = 160
    ) async -> CGImage? {
        let fullKey = Self.scopedCacheKey(
            serverKey: "",
            identity: "",
            userID: cacheKey,
            versionKey: nil,
            maxPixelSize: maxPixelSize
        )
        return await decodeWithFullKey(data: data, fullKey: fullKey, maxPixelSize: maxPixelSize)
    }

    private func decodeWithFullKey(
        data: Data,
        fullKey: String,
        maxPixelSize: Int
    ) async -> CGImage? {
        if var entry = decodedCache[fullKey] {
            accessCounter &+= 1
            entry.lastAccess = accessCounter
            decodedCache[fullKey] = entry
            return entry.image
        }
        if let existingTask = inFlightTasks[fullKey] {
            return await existingTask.value
        }

        let capturedGeneration = scopeGeneration
        let boundedSize = max(32, maxPixelSize)
        let task = Task<CGImage?, Never> { [weak self] in
            guard let self else { return nil }
            await self.acquireDecodeSlot()
            let decoded = await Task.detached(priority: .utility) { () -> CGImage? in
                guard !data.isEmpty,
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    return nil
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: boundedSize,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            await self.releaseDecodeSlot()
            return decoded
        }

        inFlightTasks[fullKey] = task
        let image = await task.value
        guard capturedGeneration == scopeGeneration else {
            return nil
        }
        inFlightTasks.removeValue(forKey: fullKey)

        if let image {
            storeDecoded(image, forKey: fullKey)
        }
        return image
    }

    public func decodeBatch(
        items: [(cacheKey: String, data: Data)],
        maxPixelSize: Int = 160
    ) async -> [String: CGImage] {
        await withTaskGroup(of: (String, CGImage?).self) { group in
            for item in items {
                group.addTask {
                    let img = await self.decode(data: item.data, cacheKey: item.cacheKey, maxPixelSize: maxPixelSize)
                    return (item.cacheKey, img)
                }
            }
            var results: [String: CGImage] = [:]
            for await (key, image) in group {
                if let image {
                    results[key] = image
                }
            }
            return results
        }
    }

    public func cachedEntryCount() -> Int {
        decodedCache.count
    }

    public func clearAll() {
        scopeGeneration &+= 1
        activeScopeKey = nil
        decodedCache.removeAll()
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    private func storeDecoded(_ image: CGImage, forKey key: String) {
        while decodedCache.count >= maxCachedEntries,
              let oldestKey = decodedCache.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            decodedCache.removeValue(forKey: oldestKey)
        }
        accessCounter &+= 1
        decodedCache[key] = (image: image, lastAccess: accessCounter)
    }

    private func acquireDecodeSlot() async {
        if activeDecodeCount < maxConcurrentDecodes {
            activeDecodeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseDecodeSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeDecodeCount = max(0, activeDecodeCount - 1)
        }
    }
}

public extension Image {
    init(cgImageDecorative cgImage: CGImage) {
        self.init(decorative: cgImage, scale: 2.0, orientation: .up)
    }
}

// MARK: - Circular User Avatar View

public struct MumboAvatarView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let userID: String
    public let displayName: String
    public let size: CGFloat
    public let serverKey: String
    public let identity: String
    public let sessionScopeGeneration: UInt64
    public let versionKey: String?
    public let isTalking: Bool
    public let usesBarePlaceholder: Bool
    public let usesInitialFallback: Bool
    public let loadAvatar: ((String, String?) async throws -> Data?)?

    @State private var decodedImage: CGImage?
    @State private var lastLoadedKey: String?

    public init(
        userID: String,
        displayName: String,
        size: CGFloat = 20,
        serverKey: String = "",
        identity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        versionKey: String? = nil,
        isTalking: Bool = false,
        usesBarePlaceholder: Bool = false,
        usesInitialFallback: Bool = false,
        loadAvatar: ((String, String?) async throws -> Data?)? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.size = size
        self.serverKey = serverKey
        self.identity = identity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.versionKey = versionKey
        self.isTalking = isTalking
        self.usesBarePlaceholder = usesBarePlaceholder
        self.usesInitialFallback = usesInitialFallback
        self.loadAvatar = loadAvatar
    }

    private var taskKey: String {
        "\(sessionScopeGeneration):\(MumboAvatarCache.scopedDecodeDigest(serverKey: serverKey, identity: identity, targetUserID: userID, versionKey: versionKey, maxPixelSize: max(64, Int((size * 3).rounded()))))"
    }

    public var body: some View {
        Group {
            if usesBarePlaceholder {
                barePlaceholderBody
            } else {
                standardBody
            }
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isTalking)
        .accessibilityLabel("\(displayName) avatar")
        .task(id: taskKey) {
            await fetchAndDecodeIfNeeded()
        }
    }

    @ViewBuilder
    private var barePlaceholderBody: some View {
        if let decodedImage {
            Image(cgImageDecorative: decodedImage)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay {
                    if isTalking {
                        Circle()
                            .strokeBorder(Color.green, lineWidth: 1.75)
                    }
                }
                .shadow(color: isTalking ? Color.green.opacity(0.68) : .clear, radius: isTalking ? 5 : 0)
        } else {
            Image(systemName: "person.fill")
                .font(.system(size: max(10, size * 0.58), weight: .semibold))
                .foregroundStyle(isTalking ? Color.green : .secondary)
                .shadow(color: isTalking ? Color.green.opacity(0.72) : .clear, radius: isTalking ? 5 : 0)
        }
    }

    private var standardBody: some View {
        ZStack {
            if let decodedImage {
                Image(cgImageDecorative: decodedImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if usesInitialFallback {
                Circle()
                    .fill(Self.initialFallbackColor(for: userID.isEmpty ? displayName : userID))
                Text(Self.initialCharacter(from: displayName, fallback: userID))
                    .font(.system(size: max(8, (size * 0.50).rounded()), weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Circle()
                    .fill(isTalking ? Color.green.opacity(0.22) : Color.primary.opacity(0.08))
                Image(systemName: "person.fill")
                    .font(.system(size: max(10, size * 0.52), weight: .semibold))
                    .foregroundStyle(isTalking ? Color.green : .secondary)
            }

            if !usesInitialFallback || isTalking {
                Circle()
                    .strokeBorder(
                        isTalking ? Color.green : Color.primary.opacity(0.10),
                        lineWidth: isTalking ? 1.75 : 0.75
                    )
            }
        }
        .shadow(color: isTalking ? Color.green.opacity(0.65) : .clear, radius: isTalking ? 4 : 0)
    }

    /// Deterministic initial letter matching `MessagesView.avatarInitial`.
    public static func initialCharacter(from displayName: String, fallback: String = "") -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first {
            return String(first).uppercased()
        }
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmedFallback.first {
            return String(first).uppercased()
        }
        return "?"
    }

    /// High-contrast WCAG AA (`>= 4.5:1` with white text) deterministic fallback palette.
    public static func initialFallbackColor(for seed: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.118, green: 0.384, blue: 0.816), // #1E62D0
            Color(red: 0.180, green: 0.490, blue: 0.196), // #2E7D32
            Color(red: 0.416, green: 0.106, blue: 0.604), // #6A1B9A
            Color(red: 0.718, green: 0.278, blue: 0.165), // #B7472A
            Color(red: 0.000, green: 0.412, blue: 0.361), // #00695C
            Color(red: 0.271, green: 0.353, blue: 0.392)  // #455A64
        ]
        var hash: UInt64 = 1469598103934665603
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }

    private func fetchAndDecodeIfNeeded() async {
        guard let loadAvatar else { return }
        if lastLoadedKey == taskKey && decodedImage != nil { return }
        let capturedKey = taskKey
        decodedImage = nil
        do {
            guard let data = try await loadAvatar(userID, versionKey) else {
                if !Task.isCancelled && capturedKey == taskKey {
                    decodedImage = nil
                    lastLoadedKey = capturedKey
                }
                return
            }
            let pixelTarget = max(64, Int((size * 3).rounded()))
            let cg = await MumboAvatarDecodeBatcher.shared.decode(
                data: data,
                serverKey: serverKey,
                identity: identity,
                userID: userID,
                versionKey: versionKey,
                maxPixelSize: pixelTarget
            )
            if !Task.isCancelled && capturedKey == taskKey {
                decodedImage = cg
                lastLoadedKey = capturedKey
            }
        } catch {
            if !Task.isCancelled && capturedKey == taskKey {
                decodedImage = nil
            }
        }
    }
}

// MARK: - User Profile Inspector Popover

public struct UserProfileInspectorPopover: View {
    public let participant: MumboParticipant
    public let initialProfile: MumboUserProfile?
    public let serverKey: String
    public let identity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionKey: String?
    public let onLoadProfile: ((String) async throws -> MumboUserProfile)?
    public let onLoadAvatar: ((String, String?) async throws -> Data?)?
    public let onSendDirectMessage: (() -> Void)?
    public let onOpenAudioSettings: (() -> Void)?
    public let onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var profile: MumboUserProfile?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var showingResetSheet: Bool = false
    @State private var resetReason: String = ""
    @State private var adminTokenInput: String = ""
    @State private var isResettingBio: Bool = false
    @State private var resetStatusMessage: String?

    public init(
        participant: MumboParticipant,
        initialProfile: MumboUserProfile? = nil,
        serverKey: String = "",
        identity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionKey: String? = nil,
        onLoadProfile: ((String) async throws -> MumboUserProfile)? = nil,
        onLoadAvatar: ((String, String?) async throws -> Data?)? = nil,
        onSendDirectMessage: (() -> Void)? = nil,
        onOpenAudioSettings: (() -> Void)? = nil,
        onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)? = nil
    ) {
        self.participant = participant
        self.initialProfile = initialProfile
        self.serverKey = serverKey
        self.identity = identity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionKey = avatarVersionKey
        self.onLoadProfile = onLoadProfile
        self.onLoadAvatar = onLoadAvatar
        self.onSendDirectMessage = onSendDirectMessage
        self.onOpenAudioSettings = onOpenAudioSettings
        self.onResetUserBio = onResetUserBio
        _profile = State(initialValue: initialProfile)
    }

    private var effectiveDisplayName: String {
        if let name = profile?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return participant.displayName
    }

    private var effectiveAvatarVersion: String? {
        if let etag = MumboAvatarCache.formatStrongETag(profile?.avatarETag) {
            return etag
        }
        return avatarVersionKey
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            Divider()

            bioSection

            if let resetStatusMessage {
                Text(resetStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if onSendDirectMessage != nil || onOpenAudioSettings != nil || onResetUserBio != nil {
                Divider()
                actionButtons
            }
        }
        .padding(16)
        .frame(width: 300)
        .task(id: participant.id) {
            await loadProfile()
        }
        .sheet(isPresented: $showingResetSheet) {
            moderatorResetBioSheet
        }
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            MumboAvatarView(
                userID: participant.id,
                displayName: effectiveDisplayName,
                size: 56,
                serverKey: serverKey,
                identity: identity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: effectiveAvatarVersion,
                isTalking: participant.effectiveIsTalking,
                usesInitialFallback: true,
                loadAvatar: onLoadAvatar
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(effectiveDisplayName)
                    .font(.headline)
                    .lineLimit(1)

                Text("@\(participant.id)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if participant.isSelf {
                        badgePill("You", color: .mumboSelfAccent(for: colorScheme))
                    }
                    if participant.isPrioritySpeaker {
                        badgePill("Priority", color: .yellow)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var bioSection: some View {
        if isLoading && profile == nil {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading profile…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        } else if let errorMessage, profile == nil {
            VStack(alignment: .leading, spacing: 6) {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Retry") {
                    Task { await loadProfile() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if let bio = profile?.bio, !bio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("BIO")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    RestrictedMarkdownView(markdown: bio, detectAutoLinks: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
                .frame(maxHeight: 160)
            }
        } else {
            Text("No bio set.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !participant.isSelf, let onSendDirectMessage {
                    Button(action: onSendDirectMessage) {
                        Label("Message", systemImage: "envelope")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if !participant.isSelf, let onOpenAudioSettings {
                    Button(action: onOpenAudioSettings) {
                        Label("Audio", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }

            if !participant.isSelf, onResetUserBio != nil {
                Button(role: .destructive) {
                    resetReason = ""
                    adminTokenInput = ""
                    resetStatusMessage = nil
                    showingResetSheet = true
                } label: {
                    Label("Reset User Bio…", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Reset bio for \(effectiveDisplayName)")
            }
        }
    }

    private var moderatorResetBioSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Reset User Bio")
                .font(.headline)

            Text("This clears @\(participant.id)'s bio on the server and records a redacted moderator audit entry. Your own bio is never modified.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Optional reason for audit log", text: $resetReason)
                .textFieldStyle(.roundedBorder)

            SecureField("Moderator / Admin Bearer Token", text: $adminTokenInput)
                .textFieldStyle(.roundedBorder)

            Text("The bearer token is used in memory for this request only and is never stored or logged.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack {
                Button("Cancel") {
                    adminTokenInput = ""
                    showingResetSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Reset Bio", role: .destructive) {
                    Task { await performResetBio() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(isResettingBio || adminTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func loadProfile() async {
        guard let onLoadProfile else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            profile = try await onLoadProfile(participant.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performResetBio() async {
        guard let onResetUserBio else { return }
        let token = adminTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        isResettingBio = true
        defer {
            isResettingBio = false
            adminTokenInput = ""
        }
        do {
            let reason = resetReason.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await onResetUserBio(participant.id, reason.isEmpty ? nil : reason, token)
            profile = response.profile
            resetStatusMessage = "Bio reset for @\(participant.id)."
            showingResetSheet = false
        } catch {
            resetStatusMessage = "Reset failed: \(error.localizedDescription)"
            showingResetSheet = false
        }
    }
}

// MARK: - Self Profile & Bio Editor (Preferences)

public struct SelfProfilePreferencesSection: View {
    @ObservedObject var store: MumboSessionStore

    private enum BioEditorTab: String, CaseIterable, Identifiable {
        case edit = "Edit"
        case preview = "Preview"
        var id: String { rawValue }
    }

    @State private var displayNameDraft: String = ""
    @State private var bioDraft: String = ""
    @State private var bioTab: BioEditorTab = .edit
    @State private var cropToSquare: Bool = true
    @State private var isLoadingProfile: Bool = false
    @State private var isSavingProfile: Bool = false
    @State private var isUploadingAvatar: Bool = false
    @State private var showingAvatarImporter: Bool = false
    @State private var lastCompressedSummary: String?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    private var selfIdentity: String? {
        guard let id = store.activeBookmark?.identity.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            return nil
        }
        return id
    }

    private var canEditOnServer: Bool {
        store.isConnectedToServer && store.activeChannelID != nil && selfIdentity != nil
    }

    private var bioByteCount: Int {
        bioDraft
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .utf8.count
    }

    private var validationErrorText: String? {
        do {
            _ = try MumboProfileValidation.validateDisplayName(displayNameDraft)
            _ = try MumboProfileValidation.validateBio(bioDraft)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var currentProfile: MumboUserProfile? {
        guard let selfIdentity else { return nil }
        return store.userProfilesByID[selfIdentity]
    }

    public var body: some View {
        Form {
            if !canEditOnServer {
                Section("Profile") {
                    Label("Join a voice channel on a connected server to edit your profile and avatar.", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                avatarSection
                profileFieldsSection
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .fileImporter(
            isPresented: $showingAvatarImporter,
            allowedContentTypes: [.png, .jpeg, .webP, .heic, .image],
            allowsMultipleSelection: false
        ) { result in
            handlePickedAvatar(result)
        }
        .task(id: selfIdentity) {
            await loadSelfProfile()
        }
    }

    private var avatarSection: some View {
        Section("Avatar") {
            HStack(spacing: 16) {
                MumboAvatarView(
                    userID: selfIdentity ?? "",
                    displayName: displayNameDraft.isEmpty ? (selfIdentity ?? "User") : displayNameDraft,
                    size: 72,
                    serverKey: store.currentServerKey ?? "",
                    identity: selfIdentity ?? "",
                    sessionScopeGeneration: store.sessionScopeGeneration,
                    versionKey: selfIdentity.flatMap { store.avatarVersionsByID[$0] },
                    loadAvatar: { id, etag in
                        try await store.loadUserAvatarData(userID: id, knownETag: etag)
                    }
                )

                VStack(alignment: .leading, spacing: 8) {
                    Text("@\(selfIdentity ?? "")")
                        .font(.subheadline.weight(.semibold))

                    HStack(spacing: 8) {
                        Button {
                            showingAvatarImporter = true
                        } label: {
                            Label(isUploadingAvatar ? "Uploading…" : "Choose Image…", systemImage: "photo.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isUploadingAvatar)

                        if currentProfile?.hasAvatar == true {
                            Button(role: .destructive) {
                                Task { await removeAvatar() }
                            } label: {
                                Text("Remove")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isUploadingAvatar)
                        }
                    }

                    Toggle("Center-crop to square", isOn: $cropToSquare)
                        .font(.caption)

                    if let lastCompressedSummary {
                        Text(lastCompressedSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Automatically resized to ≤512 px and compressed to JPEG ≤2 MB off the main thread.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
        }
    }

    private var profileFieldsSection: some View {
        Section("Identity & Bio") {
            VStack(alignment: .leading, spacing: 4) {
                TextField("Display Name", text: $displayNameDraft)
                HStack {
                    Spacer()
                    Text("\(displayNameDraft.count) / \(MumboProfileLimits.maxDisplayNameLength)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(displayNameDraft.count > MumboProfileLimits.maxDisplayNameLength ? .red : .secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Bio (Restricted Safe Markdown)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Bio Mode", selection: $bioTab) {
                        ForEach(BioEditorTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                }

                if bioTab == .edit {
                    TextEditor(text: $bioDraft)
                        .font(.body)
                        .frame(minHeight: 110)
                        .padding(6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.systemGray5.opacity(0.55))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                        )
                } else {
                    ScrollView {
                        if bioDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Nothing to preview.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            RestrictedMarkdownView(markdown: bioDraft, detectAutoLinks: true)
                        }
                    }
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
                    .frame(minHeight: 110, maxHeight: 180)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.systemGray5.opacity(0.45))
                    )
                }

                HStack {
                    Text("Supports **bold**, *italic*, `code`, links (http/https/mailto/mumbo). No raw HTML.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(bioByteCount) / \(MumboProfileLimits.maxBioBytes) bytes")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(bioByteCount > MumboProfileLimits.maxBioBytes ? .red : .secondary)
                }
            }

            if let validationErrorText {
                Label(validationErrorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            HStack {
                Button("Revert") {
                    syncDraftsFromProfile(currentProfile)
                    errorMessage = nil
                    statusMessage = nil
                }
                .buttonStyle(.bordered)
                .disabled(isSavingProfile || isLoadingProfile)

                Spacer()

                Button {
                    Task { await saveProfile() }
                } label: {
                    if isSavingProfile {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Save Profile")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSavingProfile || isLoadingProfile || validationErrorText != nil)
            }
        }
    }

    private func loadSelfProfile() async {
        guard let selfIdentity, canEditOnServer else { return }
        isLoadingProfile = true
        errorMessage = nil
        defer { isLoadingProfile = false }
        do {
            let profile = try await store.fetchUserProfile(userID: selfIdentity, forceRefresh: true)
            syncDraftsFromProfile(profile)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncDraftsFromProfile(_ profile: MumboUserProfile?) {
        displayNameDraft = profile?.displayName ?? store.activeBookmark?.displayName ?? ""
        bioDraft = profile?.bio ?? ""
    }

    private func saveProfile() async {
        isSavingProfile = true
        errorMessage = nil
        statusMessage = nil
        defer { isSavingProfile = false }
        do {
            let updated = try await store.updateSelfProfile(
                displayName: displayNameDraft,
                bio: bioDraft
            )
            syncDraftsFromProfile(updated)
            statusMessage = "Profile saved."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handlePickedAvatar(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            Task { await compressAndUploadAvatar(from: url) }
        }
    }

    private func compressAndUploadAvatar(from url: URL) async {
        isUploadingAvatar = true
        errorMessage = nil
        statusMessage = nil
        defer { isUploadingAvatar = false }

        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let shouldCrop = cropToSquare
            let compressed = try await Task.detached(priority: .userInitiated) {
                let rawData = try Data(contentsOf: url)
                return try MumboAvatarCompressor.compressSync(
                    data: rawData,
                    filename: url.lastPathComponent,
                    cropToSquare: shouldCrop
                )
            }.value
            _ = try await store.uploadSelfAvatar(data: compressed.data, contentType: compressed.mimeType)
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(compressed.data.count), countStyle: .file)
            lastCompressedSummary = "Uploaded \(compressed.width)×\(compressed.height) · \(sizeText) JPEG"
            statusMessage = "Avatar updated."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func removeAvatar() async {
        isUploadingAvatar = true
        errorMessage = nil
        statusMessage = nil
        defer { isUploadingAvatar = false }
        do {
            try await store.deleteSelfAvatar()
            lastCompressedSummary = nil
            statusMessage = "Avatar removed."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
