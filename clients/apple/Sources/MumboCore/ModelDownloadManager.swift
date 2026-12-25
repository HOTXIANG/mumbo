import Combine
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Download Errors & Status

/// Redacted errors thrown by `ModelDownloadManager`.
/// Error descriptions never echo query strings, auth headers, or raw biometric data.
public enum VoiceModelDownloadError: Error, LocalizedError, Equatable, Sendable {
    case invalidModelSpec(modelID: String)
    case invalidMirrorURL
    case noValidMirrors(modelID: String)
    case sizeLimitExceeded(actualBytes: Int64, maxBytes: Int64)
    case checksumMismatch(modelID: String)
    case downloadFailed(modelID: String, message: String)
    case cancelled(modelID: String)
    case cryptoUnavailable
    case fileSystemError(message: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidModelSpec(modelID):
            return "Invalid voice model specification for '\(modelID)'."
        case .invalidMirrorURL:
            return "Mirror URL must be a valid HTTPS address without embedded credentials."
        case let .noValidMirrors(modelID):
            return "No valid HTTPS download mirrors available for '\(modelID)'."
        case let .sizeLimitExceeded(actualBytes, maxBytes):
            return "Model artifact exceeded maximum allowed size (\(actualBytes) > \(maxBytes) bytes)."
        case let .checksumMismatch(modelID):
            return "SHA-256 integrity verification failed for '\(modelID)'. Temporary file removed."
        case let .downloadFailed(modelID, message):
            return "Failed to download '\(modelID)': \(message)"
        case let .cancelled(modelID):
            return "Download cancelled for '\(modelID)'."
        case .cryptoUnavailable:
            return "SHA-256 verification is unavailable on this platform."
        case let .fileSystemError(message):
            return "Local model storage error: \(message)"
        }
    }
}

/// Observable per-model installation and verification state.
public enum VoiceModelInstallStatus: Equatable, Sendable {
    case builtin
    case notDownloaded
    case downloading(progress: Double, bytesReceived: Int64, totalBytes: Int64)
    case verifying
    case installed(sizeBytes: Int64, sha256: String)
    case failed(message: String)

    public var isInstalledOrBuiltin: Bool {
        switch self {
        case .builtin, .installed: return true
        default: return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .downloading, .verifying: return true
        default: return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .builtin: return "Built-in"
        case .notDownloaded: return "Not Downloaded"
        case let .downloading(progress, _, _):
            return "Downloading \(Int((max(0.0, min(1.0, progress)) * 100.0).rounded()))%"
        case .verifying: return "Verifying SHA-256…"
        case .installed: return "Ready (SHA-256 Verified)"
        case .failed: return "Download Failed"
        }
    }
}

// MARK: - Streaming SHA-256 Helper (Zero Third-Party Dependencies)

/// Streaming SHA-256 helper backed by Apple `CryptoKit`.
public enum MumboSHA256 {
    /// Computes the lowercase 64-character hex SHA-256 digest of in-memory data.
    public static func hexDigest(of data: Data) throws -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        throw VoiceModelDownloadError.cryptoUnavailable
        #endif
    }

    /// Computes the lowercase 64-character hex SHA-256 digest of a file using bounded 64 KiB chunks.
    public static func hexDigest(ofFileAt fileURL: URL, chunkSize: Int = 65_536) throws -> String {
        #if canImport(CryptoKit)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let safeChunkSize = max(4_096, chunkSize)
        while true {
            let chunk = try handle.read(upToCount: safeChunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        throw VoiceModelDownloadError.cryptoUnavailable
        #endif
    }
}

// MARK: - Download Transport Protocol (Offline Testable)

/// Abstraction over network file downloads so unit tests run completely offline.
public protocol VoiceModelDownloadTransport: Sendable {
    /// Downloads bytes from `url` into `destinationFileURL`, reporting `(bytesReceived, expectedTotalBytes)`.
    func download(
        from url: URL,
        to destinationFileURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws
}

/// Default zero-dependency `URLSession` streaming transport.
public final class URLSessionVoiceModelDownloadTransport: VoiceModelDownloadTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func download(
        from url: URL,
        to destinationFileURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60

        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw VoiceModelDownloadError.downloadFailed(
                modelID: destinationFileURL.lastPathComponent,
                message: "HTTP \(http.statusCode)"
            )
        }

        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > maxBytes {
            throw VoiceModelDownloadError.sizeLimitExceeded(actualBytes: expected, maxBytes: maxBytes)
        }

        FileManager.default.createFile(atPath: destinationFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: destinationFileURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var received: Int64 = 0

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            received += 1
            if received > maxBytes {
                throw VoiceModelDownloadError.sizeLimitExceeded(actualBytes: received, maxBytes: maxBytes)
            }
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                onProgress(received, expected)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: false)
        }
        onProgress(received, expected)
    }
}

// MARK: - On-Demand Model Download Manager

/// Manages on-demand local downloads, mirror fallback, streaming SHA-256 verification,
/// atomic `0600` private storage (`isExcludedFromBackup = true`), disk accounting, and cleanup.
@MainActor
public final class ModelDownloadManager: ObservableObject {
    @Published public private(set) var statuses: [String: VoiceModelInstallStatus] = [:]
    @Published public private(set) var totalDiskUsageBytes: Int64 = 0

    public let modelsDirectoryURL: URL
    public let manifest: VoiceModelManifest
    private let transport: any VoiceModelDownloadTransport
    private let fileManager: FileManager
    private var activeTasks: [String: Task<URL, Error>] = [:]

    public init(
        manifest: VoiceModelManifest = .default,
        modelsDirectoryURL: URL? = nil,
        transport: (any VoiceModelDownloadTransport)? = nil,
        fileManager: FileManager = .default
    ) {
        self.manifest = manifest
        self.fileManager = fileManager
        self.transport = transport ?? URLSessionVoiceModelDownloadTransport()
        if let modelsDirectoryURL {
            self.modelsDirectoryURL = modelsDirectoryURL
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.modelsDirectoryURL = appSupport
                .appendingPathComponent("Mumbo", isDirectory: true)
                .appendingPathComponent("VoiceModels", isDirectory: true)
        }
        refreshInstalledState()
    }

    /// Returns the deterministic local storage path for a validated model ID.
    public func localFileURL(for modelID: String) -> URL? {
        guard VoiceModelValidation.isValidModelID(modelID) else { return nil }
        return modelsDirectoryURL.appendingPathComponent("\(modelID).model", isDirectory: false)
    }

    /// Returns the installed file URL if the model artifact exists on disk.
    public func installedFileURL(for modelID: String) -> URL? {
        guard let url = localFileURL(for: modelID),
              fileManager.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    /// Returns `true` if the model is built-in or verified and installed locally.
    public func isInstalled(modelID: String) -> Bool {
        statuses[modelID]?.isInstalledOrBuiltin ?? false
    }

    /// Returns `true` if all models required for `tier` are built-in or installed locally.
    public func hasRequiredModels(for tier: VoiceEnhancementTier) -> Bool {
        for modelID in tier.requiredModelIDs {
            if !isInstalled(modelID: modelID) {
                return false
            }
        }
        return true
    }

    /// Scans `modelsDirectoryURL` and refreshes per-model status and total disk usage.
    public func refreshInstalledState() {
        var nextStatuses: [String: VoiceModelInstallStatus] = [:]
        var totalBytes: Int64 = 0

        for spec in manifest.models {
            if spec.isBundledBuiltin {
                nextStatuses[spec.id] = .builtin
                continue
            }
            if let active = statuses[spec.id], active.isBusy {
                nextStatuses[spec.id] = active
                continue
            }
            if let fileURL = localFileURL(for: spec.id),
               fileManager.fileExists(atPath: fileURL.path),
               let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value {
                totalBytes += max(0, size)
                nextStatuses[spec.id] = .installed(sizeBytes: size, sha256: spec.sha256)
            } else {
                nextStatuses[spec.id] = .notDownloaded
            }
        }

        statuses = nextStatuses
        totalDiskUsageBytes = totalBytes
    }

    /// Downloads, verifies (streaming SHA-256), and atomically installs `spec` into private `0600` storage.
    @discardableResult
    public func downloadModel(
        _ spec: VoiceModelSpec,
        customMirrorBaseURL: String? = nil
    ) async throws -> URL {
        if spec.isBundledBuiltin {
            statuses[spec.id] = .builtin
            return localFileURL(for: spec.id) ?? modelsDirectoryURL
        }

        guard spec.isValid, let finalURL = localFileURL(for: spec.id) else {
            let err = VoiceModelDownloadError.invalidModelSpec(modelID: spec.id)
            statuses[spec.id] = .failed(message: err.localizedDescription)
            throw err
        }

        if let rawCustom = customMirrorBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCustom.isEmpty,
           !VoiceModelValidation.isValidHTTPSMirrorURL(rawCustom) {
            let err = VoiceModelDownloadError.invalidMirrorURL
            statuses[spec.id] = .failed(message: err.localizedDescription)
            throw err
        }

        let candidateURLs = spec.resolvedDownloadURLs(customMirrorBaseURL: customMirrorBaseURL)
        guard !candidateURLs.isEmpty else {
            let err = VoiceModelDownloadError.noValidMirrors(modelID: spec.id)
            statuses[spec.id] = .failed(message: err.localizedDescription)
            throw err
        }

        cancelDownload(modelID: spec.id)
        try ensurePrivateDirectory()

        let task = Task<URL, Error> { @MainActor [weak self] in
            guard let self else { throw VoiceModelDownloadError.cancelled(modelID: spec.id) }
            return try await self.executeDownloadWithMirrors(
                spec: spec,
                candidateURLs: candidateURLs,
                finalURL: finalURL
            )
        }
        activeTasks[spec.id] = task
        defer { activeTasks.removeValue(forKey: spec.id) }

        do {
            let url = try await task.value
            refreshInstalledState()
            return url
        } catch is CancellationError {
            statuses[spec.id] = .notDownloaded
            throw VoiceModelDownloadError.cancelled(modelID: spec.id)
        } catch let err as VoiceModelDownloadError {
            if case .cancelled = err {
                statuses[spec.id] = .notDownloaded
            } else {
                statuses[spec.id] = .failed(message: err.localizedDescription)
            }
            throw err
        } catch {
            let wrapped = VoiceModelDownloadError.downloadFailed(modelID: spec.id, message: "Network transfer failed.")
            statuses[spec.id] = .failed(message: wrapped.localizedDescription)
            throw wrapped
        }
    }

    /// Cancels any active download for `modelID`.
    public func cancelDownload(modelID: String) {
        if let existing = activeTasks.removeValue(forKey: modelID) {
            existing.cancel()
            if case .downloading = statuses[modelID] {
                statuses[modelID] = .notDownloaded
            }
        }
    }

    /// Removes a single downloaded model artifact from local storage.
    public func removeModel(modelID: String) throws {
        cancelDownload(modelID: modelID)
        guard let url = localFileURL(for: modelID) else {
            throw VoiceModelDownloadError.invalidModelSpec(modelID: modelID)
        }
        if fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                throw VoiceModelDownloadError.fileSystemError(message: error.localizedDescription)
            }
        }
        refreshInstalledState()
    }

    /// Deletes all downloaded voice model artifacts and temporary files.
    public func removeAllModels() throws {
        for modelID in Array(activeTasks.keys) {
            cancelDownload(modelID: modelID)
        }
        if fileManager.fileExists(atPath: modelsDirectoryURL.path) {
            let items = (try? fileManager.contentsOfDirectory(at: modelsDirectoryURL, includingPropertiesForKeys: nil)) ?? []
            for item in items {
                do {
                    try fileManager.removeItem(at: item)
                } catch {
                    throw VoiceModelDownloadError.fileSystemError(message: error.localizedDescription)
                }
            }
        }
        refreshInstalledState()
    }

    // MARK: - Private Helpers

    private func executeDownloadWithMirrors(
        spec: VoiceModelSpec,
        candidateURLs: [URL],
        finalURL: URL
    ) async throws -> URL {
        let maxAllowedBytes = min(VoiceModelValidation.maxModelSizeBytes, max(spec.sizeBytes, 1) * 2)
        var lastError: Error = VoiceModelDownloadError.noValidMirrors(modelID: spec.id)

        for candidateURL in candidateURLs {
            try Task.checkCancellation()
            let tempURL = modelsDirectoryURL.appendingPathComponent(".tmp-\(spec.id)-\(UUID().uuidString)", isDirectory: false)
            defer {
                if fileManager.fileExists(atPath: tempURL.path) {
                    try? fileManager.removeItem(at: tempURL)
                }
            }

            statuses[spec.id] = .downloading(progress: 0.0, bytesReceived: 0, totalBytes: spec.sizeBytes)

            do {
                try await transport.download(
                    from: candidateURL,
                    to: tempURL,
                    maxBytes: maxAllowedBytes
                ) { [weak self] received, expectedTotal in
                    let denominator = max(Int64(1), expectedTotal ?? spec.sizeBytes)
                    let progress = min(1.0, max(0.0, Double(received) / Double(denominator)))
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.statuses[spec.id] {
                            self.statuses[spec.id] = .downloading(
                                progress: progress,
                                bytesReceived: received,
                                totalBytes: expectedTotal ?? spec.sizeBytes
                            )
                        }
                    }
                }

                try Task.checkCancellation()
                statuses[spec.id] = .verifying

                let computedHex = try MumboSHA256.hexDigest(ofFileAt: tempURL)
                guard computedHex == spec.sha256 else {
                    try? fileManager.removeItem(at: tempURL)
                    throw VoiceModelDownloadError.checksumMismatch(modelID: spec.id)
                }

                // Enforce 0600 permissions + exclude from iCloud / Time Machine backup before atomic move.
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                var mutableTemp = tempURL
                try? mutableTemp.setResourceValues(resourceValues)

                if fileManager.fileExists(atPath: finalURL.path) {
                    _ = try fileManager.replaceItemAt(finalURL, withItemAt: tempURL)
                } else {
                    try fileManager.moveItem(at: tempURL, to: finalURL)
                }

                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: finalURL.path)
                var mutableFinal = finalURL
                try? mutableFinal.setResourceValues(resourceValues)

                let finalAttrs = try? fileManager.attributesOfItem(atPath: finalURL.path)
                let finalSize = (finalAttrs?[.size] as? NSNumber)?.int64Value ?? spec.sizeBytes
                statuses[spec.id] = .installed(sizeBytes: finalSize, sha256: computedHex)
                return finalURL
            } catch is CancellationError {
                throw VoiceModelDownloadError.cancelled(modelID: spec.id)
            } catch let err as VoiceModelDownloadError {
                // Checksum tampering or size violation fails closed immediately on that mirror,
                // and does NOT leave any temporary artifact behind.
                if case .checksumMismatch = err {
                    throw err
                }
                if case .sizeLimitExceeded = err {
                    throw err
                }
                lastError = err
            } catch {
                lastError = VoiceModelDownloadError.downloadFailed(
                    modelID: spec.id,
                    message: "Mirror transfer error."
                )
            }
        }

        throw lastError
    }

    private func ensurePrivateDirectory() throws {
        do {
            if !fileManager.fileExists(atPath: modelsDirectoryURL.path) {
                try fileManager.createDirectory(
                    at: modelsDirectoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: modelsDirectoryURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = modelsDirectoryURL
            try? dir.setResourceValues(values)
        } catch {
            throw VoiceModelDownloadError.fileSystemError(message: error.localizedDescription)
        }
    }
}
