import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

// MARK: - Device-Only Voiceprint Profile (Zero-Upload Privacy Guardrail)

/// Strictly device-only local speaker voiceprint embedding used by BVC L2a / L2b.
///
/// Privacy invariants (ADR 0006 §7):
/// - NEVER uploaded via `MumboAPIClient` or transmitted over LiveKit / WebRTC.
/// - NEVER logged into `MumboDiagnosticsLogBuffer` or exposed in MCP snapshots.
/// - `description` and `debugDescription` are strictly redacted and never print raw floats.
public struct MumboVoiceprintProfile: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let defaultProfileID = "local-primary"
    public static let defaultEmbeddingDimension = 192
    public static let minEnrolledDurationSeconds: Double = 5.0
    public static let maxEnrolledDurationSeconds: Double = 10.0

    public let profileID: String
    public let embedding: [Float]
    public let dimension: Int
    public let enrolledDurationSeconds: Double
    public let enrolledAt: Date
    public let versionHash: String

    enum CodingKeys: String, CodingKey {
        case profileID = "profile_id"
        case embedding
        case dimension
        case enrolledDurationSeconds = "enrolled_duration_seconds"
        case enrolledAt = "enrolled_at"
        case versionHash = "version_hash"
    }

    public init(
        profileID: String = defaultProfileID,
        embedding: [Float],
        enrolledDurationSeconds: Double,
        enrolledAt: Date = Date(),
        versionHash: String? = nil
    ) {
        let sanitized = Self.l2Normalize(embedding)
        self.profileID = profileID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultProfileID
            : profileID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.embedding = sanitized
        self.dimension = sanitized.count
        let clampedDuration = enrolledDurationSeconds.isFinite
            ? max(0.0, min(60.0, enrolledDurationSeconds))
            : 0.0
        self.enrolledDurationSeconds = clampedDuration
        self.enrolledAt = enrolledAt
        self.versionHash = versionHash ?? Self.computeVersionHash(dimension: sanitized.count, enrolledAt: enrolledAt)
    }

    public var description: String {
        "MumboVoiceprintProfile(id: \(profileID), dimension: \(dimension), enrolledSeconds: \(String(format: "%.1f", enrolledDurationSeconds)), versionHash: \(versionHash), embedding: <redacted>)"
    }

    public var debugDescription: String {
        description
    }

    /// Computes cosine similarity in `[-1.0, 1.0]` against a candidate embedding vector.
    public func cosineSimilarity(with candidate: [Float]) -> Float {
        guard !embedding.isEmpty, candidate.count == embedding.count else { return 0.0 }
        var dot: Double = 0.0
        var normA: Double = 0.0
        var normB: Double = 0.0
        for i in 0..<embedding.count {
            let a = embedding[i].isFinite ? Double(embedding[i]) : 0.0
            let b = candidate[i].isFinite ? Double(candidate[i]) : 0.0
            dot += a * b
            normA += a * a
            normB += b * b
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-12, denom.isFinite else { return 0.0 }
        let cosine = dot / denom
        return Float(max(-1.0, min(1.0, cosine)))
    }

    /// Deterministically computes an L2-normalized local embedding from transient in-memory PCM samples.
    /// Raw PCM samples are never persisted to disk.
    public static func computeLocalEmbedding(
        fromNormalizedPCMFrames samples: [Float],
        dimension: Int = defaultEmbeddingDimension
    ) -> [Float] {
        let safeDim = max(16, min(512, dimension))
        guard !samples.isEmpty else {
            return Array(repeating: 0.0, count: safeDim)
        }
        var bins = Array(repeating: Double(0.0), count: safeDim)
        let count = samples.count
        for (idx, raw) in samples.enumerated() {
            let s = raw.isFinite ? Double(max(-1.0, min(1.0, raw))) : 0.0
            let bin = idx % safeDim
            // Fold signed energy + zero-crossing differential into deterministic feature bins.
            let prev = idx > 0 && samples[idx - 1].isFinite ? Double(samples[idx - 1]) : 0.0
            bins[bin] += abs(s) + 0.25 * (s - prev)
        }
        let invCount = 1.0 / Double(max(1, count))
        let floatBins = bins.map { Float($0 * invCount) }
        return l2Normalize(floatBins)
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Double = 0.0
        for v in vector where v.isFinite {
            let d = Double(v)
            sumSq += d * d
        }
        let norm = sqrt(sumSq)
        guard norm > 1e-12, norm.isFinite else {
            return Array(repeating: 0.0, count: vector.count)
        }
        return vector.map { v in
            guard v.isFinite else { return 0.0 }
            return Float(Double(v) / norm)
        }
    }

    private static func computeVersionHash(dimension: Int, enrolledAt: Date) -> String {
        let seed = "mumbo.voiceprint.v1|\(dimension)|\(Int64(enrolledAt.timeIntervalSince1970))"
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        #else
        return "v1-\(dimension)"
        #endif
    }
}

// MARK: - Voiceprint Store Protocol & Errors

public enum MumboVoiceprintStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidProfileID
    case invalidEmbedding
    case encodingFailed
    case decodingFailed
    case interactionNotAllowed
    case storageFailed(status: Int32)
    case fileSystemError(message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidProfileID:
            return "Invalid local voiceprint identifier."
        case .invalidEmbedding:
            return "Voiceprint embedding is empty or malformed."
        case .encodingFailed:
            return "Failed to encode local voiceprint."
        case .decodingFailed:
            return "Failed to decode local voiceprint."
        case .interactionNotAllowed:
            return "Device secure storage is temporarily locked."
        case let .storageFailed(status):
            return "Local voiceprint storage failed (status \(status))."
        case let .fileSystemError(message):
            return "Local voiceprint file storage failed: \(message)"
        }
    }
}

/// Device-only storage boundary for local speaker voiceprints.
public protocol MumboVoiceprintStore: Sendable {
    func save(_ profile: MumboVoiceprintProfile) throws
    func load(profileID: String) throws -> MumboVoiceprintProfile?
    func exists(profileID: String) -> Bool
    func clear(profileID: String) throws
    func clearAll() throws
}

public extension MumboVoiceprintStore {
    func loadPrimary() throws -> MumboVoiceprintProfile? {
        try load(profileID: MumboVoiceprintProfile.defaultProfileID)
    }

    func hasPrimaryVoiceprint() -> Bool {
        exists(profileID: MumboVoiceprintProfile.defaultProfileID)
    }

    func clearPrimary() throws {
        try clear(profileID: MumboVoiceprintProfile.defaultProfileID)
    }
}

// MARK: - Apple Keychain Backend (ThisDeviceOnly, Non-Synchronizable)

/// Stores local voiceprint profiles in the Apple Keychain with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = false`
/// so embeddings never sync to iCloud Keychain or leave the device.
public final class MumboKeychainVoiceprintStore: MumboVoiceprintStore, @unchecked Sendable {
    public static let defaultService = "com.mumbo.voiceprint.local.v1"

    public let service: String
    private let lock = NSLock()

    public init(service: String = defaultService) {
        self.service = service
    }

    public func save(_ profile: MumboVoiceprintProfile) throws {
        guard !profile.embedding.isEmpty else {
            throw MumboVoiceprintStoreError.invalidEmbedding
        }
        guard let encoded = try? JSONEncoder().encode(profile) else {
            throw MumboVoiceprintStoreError.encodingFailed
        }

        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profile.profileID,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        var attributes = query
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData as String] = encoded

        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let updateAttributes: [String: Any] = [
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                kSecValueData as String: encoded
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus == errSecSuccess {
                return
            }
            throw Self.mapStatus(updateStatus)
        }
        throw Self.mapStatus(addStatus)
        #else
        throw MumboVoiceprintStoreError.storageFailed(status: -1)
        #endif
    }

    public func load(profileID: String) throws -> MumboVoiceprintProfile? {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        if status != errSecSuccess {
            throw Self.mapStatus(status)
        }
        guard let data = item as? Data,
              let decoded = try? JSONDecoder().decode(MumboVoiceprintProfile.self, from: data) else {
            throw MumboVoiceprintStoreError.decodingFailed
        }
        return decoded
        #else
        throw MumboVoiceprintStoreError.storageFailed(status: -1)
        #endif
    }

    public func exists(profileID: String) -> Bool {
        (try? load(profileID: profileID)) != nil
    }

    public func clear(profileID: String) throws {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw Self.mapStatus(status)
        #else
        throw MumboVoiceprintStoreError.storageFailed(status: -1)
        #endif
    }

    public func clearAll() throws {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw Self.mapStatus(status)
        #else
        throw MumboVoiceprintStoreError.storageFailed(status: -1)
        #endif
    }

    #if canImport(Security)
    private static func mapStatus(_ status: OSStatus) -> MumboVoiceprintStoreError {
        if status == errSecInteractionNotAllowed {
            return .interactionNotAllowed
        }
        return .storageFailed(status: status)
    }
    #endif
}

// MARK: - 0600 Local File Fallback Backend (Headless CLI / Non-Keychain Environments)

/// Stores local voiceprints atomically in a private `0700` directory with `0600` file
/// permissions and `isExcludedFromBackup = true`.
public final class MumboLocalFileVoiceprintStore: MumboVoiceprintStore, @unchecked Sendable {
    public let directoryURL: URL
    private let lock = NSLock()
    private let fileManager: FileManager

    public init(directoryURL: URL, fileManager: FileManager = .default) {
        self.directoryURL = directoryURL
        self.fileManager = fileManager
    }

    public func save(_ profile: MumboVoiceprintProfile) throws {
        guard !profile.embedding.isEmpty else {
            throw MumboVoiceprintStoreError.invalidEmbedding
        }
        guard let fileURL = try fileURL(for: profile.profileID) else {
            throw MumboVoiceprintStoreError.invalidProfileID
        }
        guard let data = try? JSONEncoder().encode(profile) else {
            throw MumboVoiceprintStoreError.encodingFailed
        }

        lock.lock()
        defer { lock.unlock() }

        try ensurePrivateDirectoryLocked()
        let tempURL = directoryURL.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: false)
        do {
            try data.write(to: tempURL, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableTemp = tempURL
            try? mutableTemp.setResourceValues(values)

            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: fileURL)
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            var mutableFinal = fileURL
            try? mutableFinal.setResourceValues(values)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw MumboVoiceprintStoreError.fileSystemError(message: error.localizedDescription)
        }
    }

    public func load(profileID: String) throws -> MumboVoiceprintProfile? {
        guard let fileURL = try fileURL(for: profileID) else {
            throw MumboVoiceprintStoreError.invalidProfileID
        }
        lock.lock()
        defer { lock.unlock() }

        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            guard let decoded = try? JSONDecoder().decode(MumboVoiceprintProfile.self, from: data) else {
                throw MumboVoiceprintStoreError.decodingFailed
            }
            return decoded
        } catch let err as MumboVoiceprintStoreError {
            throw err
        } catch {
            throw MumboVoiceprintStoreError.fileSystemError(message: error.localizedDescription)
        }
    }

    public func exists(profileID: String) -> Bool {
        guard let fileURL = try? fileURL(for: profileID) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return fileManager.fileExists(atPath: fileURL.path)
    }

    public func clear(profileID: String) throws {
        guard let fileURL = try fileURL(for: profileID) else {
            throw MumboVoiceprintStoreError.invalidProfileID
        }
        lock.lock()
        defer { lock.unlock() }

        if fileManager.fileExists(atPath: fileURL.path) {
            do {
                try fileManager.removeItem(at: fileURL)
            } catch {
                throw MumboVoiceprintStoreError.fileSystemError(message: error.localizedDescription)
            }
        }
    }

    public func clearAll() throws {
        lock.lock()
        defer { lock.unlock() }

        guard fileManager.fileExists(atPath: directoryURL.path) else { return }
        let items = (try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            do {
                try fileManager.removeItem(at: item)
            } catch {
                throw MumboVoiceprintStoreError.fileSystemError(message: error.localizedDescription)
            }
        }
    }

    private func fileURL(for profileID: String) throws -> URL? {
        let trimmed = profileID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return nil
        }
        return directoryURL.appendingPathComponent("\(trimmed).voiceprint", isDirectory: false)
    }

    private func ensurePrivateDirectoryLocked() throws {
        do {
            if !fileManager.fileExists(atPath: directoryURL.path) {
                try fileManager.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = directoryURL
            try? dir.setResourceValues(values)
        } catch {
            throw MumboVoiceprintStoreError.fileSystemError(message: error.localizedDescription)
        }
    }
}

// MARK: - In-Memory Test Double

/// Thread-safe in-memory voiceprint store for fast offline unit tests and SwiftUI previews.
public final class MumboInMemoryVoiceprintStore: MumboVoiceprintStore, @unchecked Sendable {
    private let lock = NSLock()
    private var profiles: [String: MumboVoiceprintProfile] = [:]

    public init(initialProfiles: [MumboVoiceprintProfile] = []) {
        for p in initialProfiles {
            profiles[p.profileID] = p
        }
    }

    public func save(_ profile: MumboVoiceprintProfile) throws {
        guard !profile.embedding.isEmpty else {
            throw MumboVoiceprintStoreError.invalidEmbedding
        }
        lock.lock()
        defer { lock.unlock() }
        profiles[profile.profileID] = profile
    }

    public func load(profileID: String) throws -> MumboVoiceprintProfile? {
        lock.lock()
        defer { lock.unlock() }
        return profiles[profileID]
    }

    public func exists(profileID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return profiles[profileID] != nil
    }

    public func clear(profileID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        profiles.removeValue(forKey: profileID)
    }

    public func clearAll() throws {
        lock.lock()
        defer { lock.unlock() }
        profiles.removeAll()
    }
}
