import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Canonical Update Constants

public enum AppUpdateDefaults {
    /// Official rolling stable manifest URL on GitHub Releases (`ADR 0007`).
    public static let stableManifestURL = URL(
        string: "https://github.com/mumbo-org/mumbo/releases/latest/download/update-manifest.json"
    )!

    /// Official opt-in rolling preview manifest URL on GitHub Releases (`ADR 0007`).
    public static let previewManifestURL = URL(
        string: "https://github.com/mumbo-org/mumbo/releases/download/preview/update-manifest.json"
    )!

    /// Maximum allowed downloadable artifact size (1 GiB, matching `protocol/update-manifest.schema.json`).
    public static let maxArtifactSizeBytes: Int64 = 1_073_741_824

    /// Maximum allowed `update-manifest.json` payload size (1 MiB).
    public static let maxManifestSizeBytes: Int64 = 1_048_576

    /// Maximum allowed `artifacts` array length (matching schema).
    public static let maxArtifactCount: Int = 32

    /// Maximum allowed `mirror_urls` length per artifact (matching schema).
    public static let maxMirrorURLCount: Int = 16

    /// Maximum allowed `release_notes_markdown` character length (matching schema).
    public static let maxReleaseNotesLength: Int = 16_384

    /// Default interval between automatic background update checks (4 hours).
    public static let defaultAutoCheckIntervalSeconds: TimeInterval = 14_400

    /// Default fallback bundle identifier when running outside a `.app` bundle.
    public static let defaultMacOSBundleIdentifier = "com.mumbo.apple"

    /// Current runtime update platform.
    public static var currentPlatform: UpdatePlatform {
        #if os(macOS)
        return .macos
        #elseif os(iOS)
        return .ios
        #else
        return .macos
        #endif
    }

    /// Current runtime CPU architecture.
    public static var currentArch: UpdateArch {
        #if arch(arm64)
        return .arm64
        #elseif arch(x86_64)
        return .x64
        #else
        return .universal
        #endif
    }
}

// MARK: - Channel & Schema Enums

public enum UpdateChannel: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case stable
    case preview

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stable: return "Stable"
        case .preview: return "Preview"
        }
    }

    public var defaultManifestURL: URL {
        switch self {
        case .stable: return AppUpdateDefaults.stableManifestURL
        case .preview: return AppUpdateDefaults.previewManifestURL
        }
    }
}

public enum UpdatePlatform: String, Codable, Hashable, Sendable {
    case macos
    case ios
    case windows
    case linux
    case android
    case web
}

public enum UpdateArch: String, Codable, Hashable, Sendable {
    case universal
    case arm64
    case x64
    case noarch
}

public enum UpdateArtifactFormat: String, Codable, Hashable, Sendable {
    case dmg
    case zip
    case tarGz = "tar_gz"
    case apk
    case appStoreLink = "app_store_link"
    case releaseLink = "release_link"
    case webBundle = "web_bundle"
}

public enum UpdateInstallMode: String, Codable, Hashable, Sendable {
    case inAppReplace = "in_app_replace"
    case apkPackageInstaller = "apk_package_installer"
    case externalReleaseLink = "external_release_link"
    case webReload = "web_reload"
}

// MARK: - Strict Semantic Version 2.0.0 Parser & Comparator

public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]
    public let buildMetadata: [String]

    public var description: String {
        var base = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            base += "-\(prerelease.joined(separator: "."))"
        }
        if !buildMetadata.isEmpty {
            base += "+\(buildMetadata.joined(separator: "."))"
        }
        return base
    }

    public init(
        major: Int,
        minor: Int,
        patch: Int,
        prerelease: [String] = [],
        buildMetadata: [String] = []
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.buildMetadata = buildMetadata
    }

    /// Strictly parses a SemVer 2.0.0 string without a leading `v` or leading zeroes.
    public init?(parsing raw: String) {
        guard raw.count >= 5, raw.count <= 64 else { return nil }
        guard !raw.hasPrefix("v"), !raw.hasPrefix("V") else { return nil }
        guard raw.unicodeScalars.allSatisfy({ $0.isASCII && !$0.properties.isWhitespace }) else { return nil }

        let plusParts = raw.split(separator: "+", omittingEmptySubsequences: false)
        guard plusParts.count <= 2 else { return nil }

        let beforeBuild = String(plusParts[0])
        let buildIds: [String]
        if plusParts.count == 2 {
            let buildStr = String(plusParts[1])
            guard !buildStr.isEmpty else { return nil }
            let ids = buildStr.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.isEmpty, ids.allSatisfy(Self.isValidIdentifier) else { return nil }
            buildIds = ids
        } else {
            buildIds = []
        }

        let coreAndPre = beforeBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreStr = String(coreAndPre[0])
        let coreParts = coreStr.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard coreParts.count == 3,
              let major = Self.parseStrictNonNegativeInt(coreParts[0]),
              let minor = Self.parseStrictNonNegativeInt(coreParts[1]),
              let patch = Self.parseStrictNonNegativeInt(coreParts[2]) else {
            return nil
        }

        let preIds: [String]
        if coreAndPre.count == 2 {
            let preStr = String(coreAndPre[1])
            guard !preStr.isEmpty else { return nil }
            let ids = preStr.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.isEmpty else { return nil }
            for id in ids {
                guard Self.isValidIdentifier(id) else { return nil }
                // Numeric prerelease identifiers must not contain leading zeroes (SemVer 2.0.0 §9).
                if Self.isAllDigits(id), id.count > 1, id.hasPrefix("0") {
                    return nil
                }
            }
            preIds = ids
        } else {
            preIds = []
        }

        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = preIds
        self.buildMetadata = buildIds
    }

    /// SemVer 2.0.0 §10: Build metadata is ignored when determining version precedence or equality.
    public static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major &&
            lhs.minor == rhs.minor &&
            lhs.patch == rhs.patch &&
            lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    /// SemVer 2.0.0 §11 precedence comparison.
    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true):
            return false
        case (true, false):
            return false // release > prerelease
        case (false, true):
            return true // prerelease < release
        case (false, false):
            let count = min(lhs.prerelease.count, rhs.prerelease.count)
            for idx in 0..<count {
                let a = lhs.prerelease[idx]
                let b = rhs.prerelease[idx]
                if a == b { continue }
                let aNum = isAllDigits(a)
                let bNum = isAllDigits(b)
                switch (aNum, bNum) {
                case (true, true):
                    if a.count != b.count { return a.count < b.count }
                    return a < b
                case (true, false):
                    return true
                case (false, true):
                    return false
                case (false, false):
                    return a < b
                }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }

    private static func isAllDigits(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    private static func isValidIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) ||
                (v >= 65 && v <= 90) ||
                (v >= 97 && v <= 122) ||
                v == 45 // '-'
        }
    }

    private static func parseStrictNonNegativeInt(_ s: String) -> Int? {
        guard isAllDigits(s) else { return nil }
        if s.count > 1 && s.hasPrefix("0") { return nil }
        return Int(s)
    }
}

// MARK: - Manifest Models

public struct UpdateArtifact: Codable, Equatable, Hashable, Sendable {
    public let platform: UpdatePlatform
    public let arch: UpdateArch
    public let format: UpdateArtifactFormat
    public let installMode: UpdateInstallMode
    public let url: String
    public let mirrorURLs: [String]?
    public let filename: String?
    public let sha256: String?
    public let sizeBytes: Int64?
    public let minOSVersion: String?

    enum CodingKeys: String, CodingKey {
        case platform
        case arch
        case format
        case installMode = "install_mode"
        case url
        case mirrorURLs = "mirror_urls"
        case filename
        case sha256
        case sizeBytes = "size_bytes"
        case minOSVersion = "min_os_version"
    }

    public init(
        platform: UpdatePlatform,
        arch: UpdateArch,
        format: UpdateArtifactFormat,
        installMode: UpdateInstallMode,
        url: String,
        mirrorURLs: [String]? = nil,
        filename: String? = nil,
        sha256: String? = nil,
        sizeBytes: Int64? = nil,
        minOSVersion: String? = nil
    ) {
        self.platform = platform
        self.arch = arch
        self.format = format
        self.installMode = installMode
        self.url = url
        self.mirrorURLs = mirrorURLs
        self.filename = filename
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.minOSVersion = minOSVersion
    }

    /// Deduplicated, HTTPS-only candidate download URLs in preference order.
    public func resolvedDownloadURLs(customMirrorBaseURL: String? = nil) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []

        func appendIfValid(_ raw: String) {
            guard AppUpdateManifestValidator.isValidHTTPSURL(raw),
                  let parsed = URL(string: raw),
                  seen.insert(raw).inserted else {
                return
            }
            result.append(parsed)
        }

        if let base = VoiceModelValidation.validatedMirrorBaseURL(customMirrorBaseURL),
           let filename,
           AppUpdateManifestValidator.isValidSafeFilename(filename) {
            let normalized = base.hasSuffix("/") ? base : "\(base)/"
            appendIfValid("\(normalized)\(filename)")
        }

        appendIfValid(url)
        for mirror in mirrorURLs ?? [] {
            appendIfValid(mirror)
        }
        return result
    }
}

public struct UpdateManifest: Codable, Equatable, Hashable, Sendable {
    public let schemaVersion: Int
    public let channel: UpdateChannel
    public let version: String
    public let tag: String
    public let generatedAt: String
    public let minSupportedVersion: String?
    public let releaseNotesURL: String?
    public let releaseNotesMarkdown: String?
    public let artifacts: [UpdateArtifact]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case channel
        case version
        case tag
        case generatedAt = "generated_at"
        case minSupportedVersion = "min_supported_version"
        case releaseNotesURL = "release_notes_url"
        case releaseNotesMarkdown = "release_notes_markdown"
        case artifacts
    }

    public init(
        schemaVersion: Int = 1,
        channel: UpdateChannel,
        version: String,
        tag: String,
        generatedAt: String,
        minSupportedVersion: String? = nil,
        releaseNotesURL: String? = nil,
        releaseNotesMarkdown: String? = nil,
        artifacts: [UpdateArtifact]
    ) {
        self.schemaVersion = schemaVersion
        self.channel = channel
        self.version = version
        self.tag = tag
        self.generatedAt = generatedAt
        self.minSupportedVersion = minSupportedVersion
        self.releaseNotesURL = releaseNotesURL
        self.releaseNotesMarkdown = releaseNotesMarkdown
        self.artifacts = artifacts
    }
}

// MARK: - State & Result Types

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String, latestVersion: String, channel: UpdateChannel)
    case updateAvailable(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        currentVersion: String,
        isMandatory: Bool
    )
    case skipped(manifest: UpdateManifest, currentVersion: String)
    case unsupportedPlatform(manifest: UpdateManifest, currentVersion: String)
}

public enum UpdateInstallState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String, checkedAt: Date)
    case updateAvailable(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        currentVersion: String,
        isMandatory: Bool
    )
    case downloading(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        progress: Double,
        receivedBytes: Int64,
        totalBytes: Int64
    )
    case verifying(manifest: UpdateManifest, artifact: UpdateArtifact)
    case readyToInstall(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        stagedBundleURL: URL,
        deferredForActiveCall: Bool
    )
    case installing(manifest: UpdateManifest, version: String)
    case failed(message: String, canRetry: Bool)

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}

// MARK: - Errors (Redacted)

public enum AppUpdateError: Error, Equatable, LocalizedError, Sendable {
    case invalidManifest(path: String, reason: String)
    case invalidURL(reason: String)
    case insecureRedirectRejected(host: String)
    case networkFailure(message: String)
    case manifestSizeLimitExceeded(actualBytes: Int64, maxBytes: Int64)
    case downloadFailed(message: String)
    case sizeLimitExceeded(actualBytes: Int64, maxBytes: Int64)
    case sizeMismatch(expectedBytes: Int64, actualBytes: Int64)
    case checksumMismatch(expected: String, actual: String)
    case unsupportedInstallMode(UpdateInstallMode)
    case bundleVerificationFailed(reason: String)
    case swapPlanningFailed(reason: String)
    case activeCallBlockingInstall
    case noMatchingArtifact
    case externalLinkRejected

    public var errorDescription: String? {
        switch self {
        case let .invalidManifest(path, reason):
            return "Invalid update manifest at \(path): \(reason)"
        case let .invalidURL(reason):
            return "Invalid update URL: \(reason)"
        case let .insecureRedirectRejected(host):
            return "Rejected insecure redirect involving \(host)."
        case let .networkFailure(message):
            return "Update check failed: \(AppUpdateService.redactSensitiveText(message))"
        case let .manifestSizeLimitExceeded(actualBytes, maxBytes):
            return "Update manifest exceeded size limit (\(actualBytes) > \(maxBytes) bytes)."
        case let .downloadFailed(message):
            return "Update download failed: \(AppUpdateService.redactSensitiveText(message))"
        case let .sizeLimitExceeded(actualBytes, maxBytes):
            return "Update artifact exceeded size limit (\(actualBytes) > \(maxBytes) bytes)."
        case let .sizeMismatch(expectedBytes, actualBytes):
            return "Update size mismatch (expected \(expectedBytes) bytes, got \(actualBytes) bytes)."
        case let .checksumMismatch(expected, actual):
            return "SHA-256 verification failed (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case let .unsupportedInstallMode(mode):
            return "Install mode '\(mode.rawValue)' is not supported for in-app replacement on this platform."
        case let .bundleVerificationFailed(reason):
            return "App bundle verification failed: \(reason)"
        case let .swapPlanningFailed(reason):
            return "Failed to stage update replacement: \(reason)"
        case .activeCallBlockingInstall:
            return "Cannot restart while a voice call is active without explicit confirmation."
        case .noMatchingArtifact:
            return "No compatible update artifact was found for this platform."
        case .externalLinkRejected:
            return "Release link was rejected because it is not a valid HTTPS URL."
        }
    }
}

// MARK: - Strict Manifest Validator

public enum AppUpdateManifestValidator {
    private static let allowedRootKeys: Set<String> = [
        "schema_version",
        "channel",
        "version",
        "tag",
        "generated_at",
        "min_supported_version",
        "release_notes_url",
        "release_notes_markdown",
        "artifacts",
    ]

    private static let requiredRootKeys: Set<String> = [
        "schema_version",
        "channel",
        "version",
        "tag",
        "generated_at",
        "artifacts",
    ]

    private static let allowedArtifactKeys: Set<String> = [
        "platform",
        "arch",
        "format",
        "install_mode",
        "url",
        "mirror_urls",
        "filename",
        "sha256",
        "size_bytes",
        "min_os_version",
    ]

    private static let requiredArtifactKeys: Set<String> = [
        "platform",
        "arch",
        "format",
        "install_mode",
        "url",
    ]

    /// Parses and strictly validates raw `update-manifest.json` data against schema v1.
    public static func parseAndValidate(data: Data) throws -> UpdateManifest {
        guard Int64(data.count) <= AppUpdateDefaults.maxManifestSizeBytes else {
            throw AppUpdateError.manifestSizeLimitExceeded(
                actualBytes: Int64(data.count),
                maxBytes: AppUpdateDefaults.maxManifestSizeBytes
            )
        }

        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw AppUpdateError.invalidManifest(path: "/", reason: "Malformed JSON.")
        }

        guard let root = rawObject as? [String: Any] else {
            throw AppUpdateError.invalidManifest(path: "/", reason: "Root must be a JSON object.")
        }

        for key in root.keys.sorted() where !allowedRootKeys.contains(key) {
            throw AppUpdateError.invalidManifest(path: "/", reason: "Unexpected property '\(key)'.")
        }
        for key in requiredRootKeys.sorted() where root[key] == nil {
            throw AppUpdateError.invalidManifest(path: "/\(key)", reason: "Missing required property.")
        }

        guard let schemaVersion = strictInt(root["schema_version"]), schemaVersion == 1 else {
            throw AppUpdateError.invalidManifest(path: "/schema_version", reason: "Must be integer 1.")
        }

        guard let channelRaw = root["channel"] as? String,
              let channel = UpdateChannel(rawValue: channelRaw) else {
            throw AppUpdateError.invalidManifest(path: "/channel", reason: "Must be 'stable' or 'preview'.")
        }

        guard let version = root["version"] as? String,
              SemanticVersion(parsing: version) != nil else {
            throw AppUpdateError.invalidManifest(path: "/version", reason: "Must be SemVer 2.0.0 without leading 'v'.")
        }

        guard let tag = root["tag"] as? String, isValidReleaseTag(tag) else {
            throw AppUpdateError.invalidManifest(path: "/tag", reason: "Must be 1...64 chars with no whitespace or control characters.")
        }

        guard let generatedAt = root["generated_at"] as? String, isValidRFC3339DateTime(generatedAt) else {
            throw AppUpdateError.invalidManifest(path: "/generated_at", reason: "Must be a valid RFC 3339 date-time timestamp.")
        }

        var minSupportedVersion: String?
        if let rawMin = root["min_supported_version"] {
            guard let minStr = rawMin as? String, SemanticVersion(parsing: minStr) != nil else {
                throw AppUpdateError.invalidManifest(
                    path: "/min_supported_version",
                    reason: "Must be SemVer 2.0.0 without leading 'v'."
                )
            }
            minSupportedVersion = minStr
        }

        var releaseNotesURL: String?
        if let rawNotesURL = root["release_notes_url"] {
            guard let notesURL = rawNotesURL as? String, isValidHTTPSURL(notesURL) else {
                throw AppUpdateError.invalidManifest(
                    path: "/release_notes_url",
                    reason: "Must be an HTTPS URL without userinfo or whitespace."
                )
            }
            releaseNotesURL = notesURL
        }

        var releaseNotesMarkdown: String?
        if let rawNotes = root["release_notes_markdown"] {
            guard let notes = rawNotes as? String, notes.count <= AppUpdateDefaults.maxReleaseNotesLength else {
                throw AppUpdateError.invalidManifest(
                    path: "/release_notes_markdown",
                    reason: "Must be a string of at most \(AppUpdateDefaults.maxReleaseNotesLength) characters."
                )
            }
            releaseNotesMarkdown = notes
        }

        guard let rawArtifacts = root["artifacts"] as? [Any],
              !rawArtifacts.isEmpty,
              rawArtifacts.count <= AppUpdateDefaults.maxArtifactCount else {
            throw AppUpdateError.invalidManifest(
                path: "/artifacts",
                reason: "Must be an array with 1...\(AppUpdateDefaults.maxArtifactCount) entries."
            )
        }

        var seenTuples = Set<String>()
        var artifacts: [UpdateArtifact] = []
        artifacts.reserveCapacity(rawArtifacts.count)

        for (index, item) in rawArtifacts.enumerated() {
            let path = "/artifacts/\(index)"
            guard let obj = item as? [String: Any] else {
                throw AppUpdateError.invalidManifest(path: path, reason: "Artifact entry must be a JSON object.")
            }
            let artifact = try parseAndValidateArtifact(obj, path: path)
            let tupleKey = "\(artifact.platform.rawValue)|\(artifact.arch.rawValue)|\(artifact.format.rawValue)"
            guard seenTuples.insert(tupleKey).inserted else {
                throw AppUpdateError.invalidManifest(
                    path: path,
                    reason: "Duplicate (platform, arch, format) tuple '\(tupleKey)'."
                )
            }
            artifacts.append(artifact)
        }

        return UpdateManifest(
            schemaVersion: schemaVersion,
            channel: channel,
            version: version,
            tag: tag,
            generatedAt: generatedAt,
            minSupportedVersion: minSupportedVersion,
            releaseNotesURL: releaseNotesURL,
            releaseNotesMarkdown: releaseNotesMarkdown,
            artifacts: artifacts
        )
    }

    private static func parseAndValidateArtifact(_ obj: [String: Any], path: String) throws -> UpdateArtifact {
        for key in obj.keys.sorted() where !allowedArtifactKeys.contains(key) {
            throw AppUpdateError.invalidManifest(path: path, reason: "Unexpected property '\(key)'.")
        }
        for key in requiredArtifactKeys.sorted() where obj[key] == nil {
            throw AppUpdateError.invalidManifest(path: "\(path)/\(key)", reason: "Missing required property.")
        }

        guard let platformRaw = obj["platform"] as? String,
              let platform = UpdatePlatform(rawValue: platformRaw) else {
            throw AppUpdateError.invalidManifest(path: "\(path)/platform", reason: "Unsupported platform.")
        }

        guard let archRaw = obj["arch"] as? String,
              let arch = UpdateArch(rawValue: archRaw) else {
            throw AppUpdateError.invalidManifest(path: "\(path)/arch", reason: "Unsupported arch.")
        }

        guard let formatRaw = obj["format"] as? String,
              let format = UpdateArtifactFormat(rawValue: formatRaw) else {
            throw AppUpdateError.invalidManifest(path: "\(path)/format", reason: "Unsupported format.")
        }

        guard let modeRaw = obj["install_mode"] as? String,
              let installMode = UpdateInstallMode(rawValue: modeRaw) else {
            throw AppUpdateError.invalidManifest(path: "\(path)/install_mode", reason: "Unsupported install_mode.")
        }

        guard let url = obj["url"] as? String, isValidHTTPSURL(url) else {
            throw AppUpdateError.invalidManifest(
                path: "\(path)/url",
                reason: "Must be an HTTPS URL without userinfo or whitespace."
            )
        }

        var mirrorURLs: [String]?
        if let rawMirrors = obj["mirror_urls"] {
            guard let arr = rawMirrors as? [Any], arr.count <= AppUpdateDefaults.maxMirrorURLCount else {
                throw AppUpdateError.invalidManifest(
                    path: "\(path)/mirror_urls",
                    reason: "Must be an array of at most \(AppUpdateDefaults.maxMirrorURLCount) HTTPS URLs."
                )
            }
            var seenMirrors = Set<String>()
            var parsedMirrors: [String] = []
            parsedMirrors.reserveCapacity(arr.count)
            for (mIdx, mItem) in arr.enumerated() {
                guard let mStr = mItem as? String, isValidHTTPSURL(mStr) else {
                    throw AppUpdateError.invalidManifest(
                        path: "\(path)/mirror_urls/\(mIdx)",
                        reason: "Must be an HTTPS URL without userinfo or whitespace."
                    )
                }
                guard seenMirrors.insert(mStr).inserted else {
                    throw AppUpdateError.invalidManifest(
                        path: "\(path)/mirror_urls",
                        reason: "mirror_urls entries must be unique."
                    )
                }
                parsedMirrors.append(mStr)
            }
            mirrorURLs = parsedMirrors
        }

        var minOSVersion: String?
        if let rawMinOS = obj["min_os_version"] {
            guard let minOS = rawMinOS as? String, !minOS.isEmpty, minOS.count <= 32 else {
                throw AppUpdateError.invalidManifest(
                    path: "\(path)/min_os_version",
                    reason: "Must be a string of 1...32 characters."
                )
            }
            minOSVersion = minOS
        }

        if installMode == .externalReleaseLink {
            for forbidden in ["filename", "sha256", "size_bytes"] where obj[forbidden] != nil {
                throw AppUpdateError.invalidManifest(
                    path: "\(path)/\(forbidden)",
                    reason: "Must be omitted when install_mode is 'external_release_link'."
                )
            }
            return UpdateArtifact(
                platform: platform,
                arch: arch,
                format: format,
                installMode: installMode,
                url: url,
                mirrorURLs: mirrorURLs,
                filename: nil,
                sha256: nil,
                sizeBytes: nil,
                minOSVersion: minOSVersion
            )
        }

        guard let filename = obj["filename"] as? String, isValidSafeFilename(filename) else {
            throw AppUpdateError.invalidManifest(
                path: "\(path)/filename",
                reason: "Must be a path-traversal-safe basename (no '/', '\\\\', or '..')."
            )
        }

        guard let sha256 = obj["sha256"] as? String,
              VoiceModelValidation.isValidSHA256Hex(sha256) else {
            throw AppUpdateError.invalidManifest(
                path: "\(path)/sha256",
                reason: "Must be a 64-character lowercase hexadecimal SHA-256 digest."
            )
        }

        guard let sizeBytes = strictInt64(obj["size_bytes"]),
              sizeBytes >= 1,
              sizeBytes <= AppUpdateDefaults.maxArtifactSizeBytes else {
            throw AppUpdateError.invalidManifest(
                path: "\(path)/size_bytes",
                reason: "Must be an integer between 1 and \(AppUpdateDefaults.maxArtifactSizeBytes)."
            )
        }

        return UpdateArtifact(
            platform: platform,
            arch: arch,
            format: format,
            installMode: installMode,
            url: url,
            mirrorURLs: mirrorURLs,
            filename: filename,
            sha256: sha256,
            sizeBytes: sizeBytes,
            minOSVersion: minOSVersion
        )
    }

    /// Reuses `VoiceModelValidation.isValidHTTPSMirrorURL` plus strict schema hostname/authority checks.
    public static func isValidHTTPSURL(_ raw: String) -> Bool {
        guard VoiceModelValidation.isValidHTTPSMirrorURL(raw) else { return false }
        let afterScheme = raw.dropFirst("https://".count)
        let authority = String(afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        guard !authority.isEmpty else { return false }

        let hostAndPort = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard hostAndPort.count <= 2 else { return false }
        let host = String(hostAndPort[0])
        if hostAndPort.count == 2 {
            let portStr = String(hostAndPort[1])
            guard (1...5).contains(portStr.count),
                  portStr.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
                return false
            }
        }
        // RFC 1035 label checks aligned with protocol/update-manifest.schema.json.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard let first = label.unicodeScalars.first, let last = label.unicodeScalars.last,
                  isASCIIAlnum(first), isASCIIAlnum(last) else {
                return false
            }
            guard label.unicodeScalars.allSatisfy({ isASCIIAlnum($0) || $0.value == 45 }) else {
                return false
            }
        }
        return true
    }

    /// Path-traversal-safe artifact basename (matching `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, no `..`).
    public static func isValidSafeFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty, filename.count <= 128 else { return false }
        guard !filename.contains(".."),
              !filename.contains("/"),
              !filename.contains("\\") else {
            return false
        }
        let scalars = Array(filename.unicodeScalars)
        guard let first = scalars.first, isASCIIAlnum(first) else { return false }
        return scalars.allSatisfy { s in
            isASCIIAlnum(s) || s.value == 46 || s.value == 95 || s.value == 45 // '.', '_', '-'
        }
    }

    /// Non-empty release tag (1...64 chars) with no whitespace or control characters.
    public static func isValidReleaseTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.count <= 64 else { return false }
        return tag.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return v > 0x20 && v != 0x7F && !scalar.properties.isWhitespace
        }
    }

    /// Validates an RFC 3339 date-time string (e.g. `2026-12-27T00:00:00Z`).
    public static func isValidRFC3339DateTime(_ raw: String) -> Bool {
        guard raw.count >= 20, raw.count <= 64 else { return false }
        guard raw.contains("T") || raw.contains("t") else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if formatter.date(from: raw) != nil {
            return true
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) != nil
    }

    /// Selects the preferred artifact for the target platform and architecture.
    public static func selectArtifact(
        from manifest: UpdateManifest,
        platform: UpdatePlatform,
        preferredArch: UpdateArch
    ) -> UpdateArtifact? {
        let candidates = manifest.artifacts.filter { $0.platform == platform }
        guard !candidates.isEmpty else { return nil }

        switch platform {
        case .macos:
            let macCandidates = candidates.filter { $0.installMode == .inAppReplace }
            return macCandidates.min { lhs, rhs in
                macOSArtifactRank(lhs, preferredArch: preferredArch) < macOSArtifactRank(rhs, preferredArch: preferredArch)
            }
        case .ios:
            let iosCandidates = candidates.filter { $0.installMode == .externalReleaseLink }
            return iosCandidates.min { lhs, rhs in
                iosArtifactRank(lhs) < iosArtifactRank(rhs)
            }
        default:
            return candidates.first
        }
    }

    private static func macOSArtifactRank(_ artifact: UpdateArtifact, preferredArch: UpdateArch) -> (Int, Int) {
        let archRank: Int
        if artifact.arch == .universal {
            archRank = 0
        } else if artifact.arch == preferredArch {
            archRank = 1
        } else {
            archRank = 2
        }

        let formatRank: Int
        switch artifact.format {
        case .dmg: formatRank = 0
        case .zip: formatRank = 1
        default: formatRank = 2
        }
        return (archRank, formatRank)
    }

    private static func iosArtifactRank(_ artifact: UpdateArtifact) -> Int {
        switch artifact.format {
        case .appStoreLink: return 0
        case .releaseLink: return 1
        default: return 2
        }
    }

    private static func isASCIIAlnum(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }

    private static func strictInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
        return num.intValue
    }

    private static func strictInt64(_ value: Any?) -> Int64? {
        guard let num = value as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
        return num.int64Value
    }
}

// MARK: - Transport Protocol (Offline Testable & Redirect-Safe)

public protocol AppUpdateTransport: Sendable {
    func fetchManifest(from url: URL, maxBytes: Int64) async throws -> Data
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws
}

/// Rejects HTTP redirects that downgrade from HTTPS or introduce embedded userinfo.
private final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url else {
            completionHandler(nil)
            return
        }
        guard AppUpdateManifestValidator.isValidHTTPSURL(nextURL.absoluteString) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Default zero-dependency `URLSession` transport enforcing HTTPS-only redirects and byte caps.
public final class URLSessionAppUpdateTransport: AppUpdateTransport, @unchecked Sendable {
    private let session: URLSession
    private let redirectDelegate: HTTPSOnlyRedirectDelegate

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let delegate = HTTPSOnlyRedirectDelegate()
        self.redirectDelegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    public init(session: URLSession) {
        self.redirectDelegate = HTTPSOnlyRedirectDelegate()
        self.session = session
    }

    public func fetchManifest(from url: URL, maxBytes: Int64) async throws -> Data {
        guard AppUpdateManifestValidator.isValidHTTPSURL(url.absoluteString) else {
            throw AppUpdateError.invalidURL(reason: "Manifest URL must use HTTPS without embedded userinfo.")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (bytes, response) = try await session.bytes(for: request)
        if let finalURL = response.url, !AppUpdateManifestValidator.isValidHTTPSURL(finalURL.absoluteString) {
            throw AppUpdateError.insecureRedirectRejected(host: finalURL.host ?? "unknown")
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AppUpdateError.networkFailure(message: "HTTP \(http.statusCode)")
        }
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > maxBytes {
            throw AppUpdateError.manifestSizeLimitExceeded(actualBytes: expected, maxBytes: maxBytes)
        }

        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            data.append(byte)
            if Int64(data.count) > maxBytes {
                throw AppUpdateError.manifestSizeLimitExceeded(actualBytes: Int64(data.count), maxBytes: maxBytes)
            }
        }
        return data
    }

    public func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        guard AppUpdateManifestValidator.isValidHTTPSURL(url.absoluteString) else {
            throw AppUpdateError.invalidURL(reason: "Artifact URL must use HTTPS without embedded userinfo.")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 120

        let (bytes, response) = try await session.bytes(for: request)
        if let finalURL = response.url, !AppUpdateManifestValidator.isValidHTTPSURL(finalURL.absoluteString) {
            throw AppUpdateError.insecureRedirectRejected(host: finalURL.host ?? "unknown")
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AppUpdateError.downloadFailed(message: "HTTP \(http.statusCode)")
        }

        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > maxBytes {
            throw AppUpdateError.sizeLimitExceeded(actualBytes: expected, maxBytes: maxBytes)
        }

        FileManager.default.createFile(
            atPath: destinationURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var received: Int64 = 0

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            received += 1
            if received > maxBytes {
                throw AppUpdateError.sizeLimitExceeded(actualBytes: received, maxBytes: maxBytes)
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

// MARK: - macOS Swap Helper Planner & Installer

public enum MacOSUpdateSwapPlanner {
    /// Escapes a string safely for POSIX `/bin/sh` single-quoted literals.
    public static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'\(escaped)'"
    }

    /// Generates a detached POSIX shell script that waits for `currentPID` to exit,
    /// atomically backs up the existing `.app` bundle, swaps in the staged verified bundle,
    /// rolls back if replacement fails, relaunches the app, and cleans up staging files.
    public static func buildSwapScript(
        stagedBundlePath: String,
        targetBundlePath: String,
        backupPath: String,
        logPath: String,
        currentPID: Int32
    ) -> String {
        let qStaged = shellQuote(stagedBundlePath)
        let qTarget = shellQuote(targetBundlePath)
        let qBackup = shellQuote(backupPath)
        let qLog = shellQuote(logPath)
        let pid = max(0, currentPID)

        return """
        #!/bin/sh
        set -eu
        PID=\(pid)
        STAGED=\(qStaged)
        TARGET=\(qTarget)
        BACKUP=\(qBackup)
        LOG=\(qLog)

        log() {
          printf '%s %s\\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" >> "$LOG" 2>/dev/null || true
        }

        cleanup() {
          rm -rf "$STAGED" 2>/dev/null || true
        }

        # Wait up to 30s for the running app process to exit cleanly.
        if [ "$PID" -gt 0 ]; then
          i=0
          while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
            sleep 0.2
            i=$((i + 1))
          done
          if kill -0 "$PID" 2>/dev/null; then
            log "abort: parent process $PID did not exit within 30s"
            exit 1
          fi
        fi

        if [ ! -d "$STAGED" ]; then
          log "abort: staged bundle missing"
          exit 1
        fi

        rm -rf "$BACKUP" 2>/dev/null || true
        if [ -d "$TARGET" ]; then
          mv "$TARGET" "$BACKUP"
        fi

        if ! mv "$STAGED" "$TARGET"; then
          log "error: swap failed; rolling back"
          if [ -d "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET" || true
          fi
          cleanup
          exit 1
        fi

        rm -rf "$BACKUP" 2>/dev/null || true
        cleanup
        log "swap succeeded; relaunching"
        /usr/bin/open -n "$TARGET"
        """
    }
}

public protocol MacOSUpdateInstaller: Sendable {
    func prepareStagedBundle(
        from downloadedFileURL: URL,
        format: UpdateArtifactFormat,
        stagingDirectory: URL
    ) async throws -> URL

    func verifyBundle(at bundleURL: URL, expectedBundleIdentifier: String?) async throws

    func scheduleSwapAndRelaunch(
        stagedBundleURL: URL,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws
}

public struct DefaultMacOSUpdateInstaller: MacOSUpdateInstaller {
    public init() {}

    public init(fileManager _: FileManager) {}

    private var fileManager: FileManager { .default }

    public func prepareStagedBundle(
        from downloadedFileURL: URL,
        format: UpdateArtifactFormat,
        stagingDirectory: URL
    ) async throws -> URL {
        #if os(macOS)
        let extractedDir = stagingDirectory.appendingPathComponent("extracted-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: extractedDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: extractedDir) }

        let destinationApp = stagingDirectory.appendingPathComponent("Mumbo-staged-\(UUID().uuidString).app", isDirectory: true)

        switch format {
        case .dmg:
            let mountPoint = stagingDirectory.appendingPathComponent("mnt-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(
                at: mountPoint,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            defer {
                _ = try? runProcess(
                    executable: "/usr/bin/hdiutil",
                    arguments: ["detach", "-force", mountPoint.path]
                )
                try? fileManager.removeItem(at: mountPoint)
            }
            let attach = try runProcess(
                executable: "/usr/bin/hdiutil",
                arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, downloadedFileURL.path]
            )
            guard attach.exitCode == 0 else {
                throw AppUpdateError.bundleVerificationFailed(reason: "Could not mount update disk image.")
            }
            guard let appInImage = findAppBundle(in: mountPoint) else {
                throw AppUpdateError.bundleVerificationFailed(reason: "Disk image does not contain an app bundle.")
            }
            let copy = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: [appInImage.path, destinationApp.path]
            )
            guard copy.exitCode == 0 else {
                throw AppUpdateError.bundleVerificationFailed(reason: "Failed to copy staged app bundle.")
            }
            return destinationApp

        case .zip:
            let extract = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", downloadedFileURL.path, extractedDir.path]
            )
            guard extract.exitCode == 0 else {
                throw AppUpdateError.bundleVerificationFailed(reason: "Could not extract update archive.")
            }
            guard let appInArchive = findAppBundle(in: extractedDir) else {
                throw AppUpdateError.bundleVerificationFailed(reason: "Update archive does not contain an app bundle.")
            }
            let canonicalRoot = extractedDir.standardizedFileURL.resolvingSymlinksInPath().path
            let canonicalApp = appInArchive.standardizedFileURL.resolvingSymlinksInPath().path
            guard canonicalApp.hasPrefix(canonicalRoot + "/") else {
                throw AppUpdateError.bundleVerificationFailed(reason: "App bundle path escaped staging directory.")
            }
            try fileManager.moveItem(at: appInArchive, to: destinationApp)
            return destinationApp

        default:
            throw AppUpdateError.bundleVerificationFailed(reason: "Unsupported macOS archive format '\(format.rawValue)'.")
        }
        #else
        throw AppUpdateError.unsupportedInstallMode(.inAppReplace)
        #endif
    }

    public func verifyBundle(at bundleURL: URL, expectedBundleIdentifier: String?) async throws {
        #if os(macOS)
        let infoPlistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            throw AppUpdateError.bundleVerificationFailed(reason: "Missing or unreadable Contents/Info.plist.")
        }

        if let expected = expectedBundleIdentifier, !expected.isEmpty, bundleID != expected {
            throw AppUpdateError.bundleVerificationFailed(
                reason: "Bundle identifier mismatch (expected '\(expected)', got '\(bundleID)')."
            )
        }

        let codesign = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", bundleURL.path]
        )
        guard codesign.exitCode == 0 else {
            throw AppUpdateError.bundleVerificationFailed(reason: "Code signature verification failed.")
        }
        #else
        throw AppUpdateError.unsupportedInstallMode(.inAppReplace)
        #endif
    }

    public func scheduleSwapAndRelaunch(
        stagedBundleURL: URL,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws {
        #if os(macOS)
        let helperDir = fileManager.temporaryDirectory
            .appendingPathComponent("mumbo-update-helper-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: helperDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let scriptURL = helperDir.appendingPathComponent("apply-update.sh")
        let logURL = helperDir.appendingPathComponent("apply-update.log")
        let backupURL = targetBundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(targetBundleURL.lastPathComponent).backup-\(UUID().uuidString)")

        let script = MacOSUpdateSwapPlanner.buildSwapScript(
            stagedBundlePath: stagedBundleURL.path,
            targetBundlePath: targetBundleURL.path,
            backupPath: backupURL.path,
            logPath: logURL.path,
            currentPID: currentPID
        )
        do {
            try Data(script.utf8).write(to: scriptURL, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            throw AppUpdateError.swapPlanningFailed(reason: "Could not write swap helper script.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptURL.path]
        process.standardInput = nil
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AppUpdateError.swapPlanningFailed(reason: "Could not launch swap helper process.")
        }
        #else
        throw AppUpdateError.unsupportedInstallMode(.inAppReplace)
        #endif
    }

    #if os(macOS)
    private func findAppBundle(in directory: URL) -> URL? {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let apps = entries.filter { entry in
            entry.pathExtension == "app" &&
                (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        }
        if let exact = apps.first(where: { $0.lastPathComponent.lowercased() == "mumbo.app" }) {
            return exact
        }
        return apps.first
    }

    private func runProcess(executable: String, arguments: [String]) throws -> (exitCode: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, errText)
    }
    #endif
}

// MARK: - App Update Service

/// Summary of an active mandatory hotfix update surfaced in persistent UI chrome.
public struct MumboMandatoryUpdateNotice: Equatable, Sendable {
    public let version: String
    public let minSupportedVersion: String?
    public let isVoiceActiveDeferred: Bool

    public init(
        version: String,
        minSupportedVersion: String?,
        isVoiceActiveDeferred: Bool
    ) {
        self.version = version
        self.minSupportedVersion = minSupportedVersion
        self.isVoiceActiveDeferred = isVoiceActiveDeferred
    }
}

/// Pure-Foundation coordinator driving periodic foreground/resume OTA update checks
/// with injectable interval, enabled predicate, and sleep hooks for offline testing.
@MainActor
public final class AppUpdateCheckScheduler {
    public typealias SleepOperation = @Sendable (TimeInterval) async throws -> Void

    private var loopTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    public private(set) var isRunning: Bool = false

    public init() {}

    public func start(
        intervalSeconds: TimeInterval,
        initialDelaySeconds: TimeInterval = 2.0,
        isEnabled: @escaping @MainActor () -> Bool,
        performCheck: @escaping @MainActor () async -> Void,
        sleep: @escaping SleepOperation = AppUpdateCheckScheduler.defaultSleep
    ) {
        stop()
        guard isEnabled() else { return }
        let safeInterval = max(0.01, intervalSeconds)
        let safeInitialDelay = max(0, initialDelaySeconds)
        generation &+= 1
        let myGeneration = generation
        isRunning = true

        loopTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == myGeneration {
                    self.loopTask = nil
                    self.isRunning = false
                }
            }
            if safeInitialDelay > 0 {
                do {
                    try await sleep(safeInitialDelay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.generation == myGeneration, isEnabled() else { return }
            await performCheck()

            while !Task.isCancelled {
                do {
                    try await sleep(safeInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == myGeneration, isEnabled() else { return }
                await performCheck()
            }
        }
    }

    public func stop() {
        generation &+= 1
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
    }

    nonisolated public static let defaultSleep: SleepOperation = { seconds in
        let clamped = min(max(0, seconds), 86_400 * 365)
        let nanos = UInt64(clamped * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanos)
    }
}

/// Zero-new-dependency update checker, SHA-256 verified macOS self-updater, and iOS release-link coordinator.
@MainActor
public final class AppUpdateService: ObservableObject {
    @Published public private(set) var state: UpdateInstallState = .idle
    @Published public private(set) var lastCheckedAt: Date?
    @Published public private(set) var skippedVersion: String?
    @Published public private(set) var activeChannel: UpdateChannel
    @Published public private(set) var isDeferredForActiveCall: Bool = false

    public let currentVersion: String
    public let platform: UpdatePlatform
    public let preferredArch: UpdateArch
    public let stagingRootURL: URL
    public let autoCheckIntervalSeconds: TimeInterval

    private let preferences: MumboPreferencesStore
    private let transport: any AppUpdateTransport
    private let installer: any MacOSUpdateInstaller
    private let fileManager: FileManager
    private let nowProvider: @Sendable () -> Date
    private let expectedBundleIdentifier: String?
    private let targetBundleURL: URL?
    private let openExternalURLHandler: @MainActor (URL) -> Bool
    private let requestTerminationHandler: @MainActor () -> Void
    private var activeDownloadTask: Task<Void, Never>?
    private let periodicScheduler = AppUpdateCheckScheduler()

    public init(
        preferences: MumboPreferencesStore,
        currentVersion: String = "0.1.0",
        platform: UpdatePlatform = AppUpdateDefaults.currentPlatform,
        preferredArch: UpdateArch = AppUpdateDefaults.currentArch,
        stagingRootURL: URL? = nil,
        autoCheckIntervalSeconds: TimeInterval = AppUpdateDefaults.defaultAutoCheckIntervalSeconds,
        expectedBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        targetBundleURL: URL? = nil,
        transport: (any AppUpdateTransport)? = nil,
        installer: (any MacOSUpdateInstaller)? = nil,
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        openExternalURL: @escaping @MainActor (URL) -> Bool = { _ in false },
        requestTermination: @escaping @MainActor () -> Void = {}
    ) {
        self.preferences = preferences
        self.currentVersion = currentVersion
        self.platform = platform
        self.preferredArch = preferredArch
        self.autoCheckIntervalSeconds = autoCheckIntervalSeconds
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.targetBundleURL = targetBundleURL ?? Self.defaultTargetBundleURL()
        self.transport = transport ?? URLSessionAppUpdateTransport()
        self.installer = installer ?? DefaultMacOSUpdateInstaller(fileManager: fileManager)
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        self.openExternalURLHandler = openExternalURL
        self.requestTerminationHandler = requestTermination
        self.activeChannel = preferences.updateChannel
        self.skippedVersion = preferences.skippedUpdateVersion
        self.lastCheckedAt = preferences.lastUpdateCheckTimestamp.map { Date(timeIntervalSince1970: $0) }

        if let stagingRootURL {
            self.stagingRootURL = stagingRootURL
        } else {
            let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.stagingRootURL = caches
                .appendingPathComponent("Mumbo", isDirectory: true)
                .appendingPathComponent("Updates", isDirectory: true)
        }
    }

    public var hasActionableUpdate: Bool {
        switch state {
        case .updateAvailable, .readyToInstall:
            return true
        default:
            return false
        }
    }

    /// Returns a notice descriptor when the current update state represents a mandatory
    /// hotfix (`currentVersion < min_supported_version`), or `nil` otherwise.
    public var mandatoryUpdateNotice: MumboMandatoryUpdateNotice? {
        switch state {
        case let .updateAvailable(manifest, _, _, isMandatory) where isMandatory:
            return MumboMandatoryUpdateNotice(
                version: manifest.version,
                minSupportedVersion: manifest.minSupportedVersion,
                isVoiceActiveDeferred: isDeferredForActiveCall
            )
        case let .downloading(manifest, _, _, _, _) where isUpdateMandatory(manifest):
            return MumboMandatoryUpdateNotice(
                version: manifest.version,
                minSupportedVersion: manifest.minSupportedVersion,
                isVoiceActiveDeferred: isDeferredForActiveCall
            )
        case let .verifying(manifest, _) where isUpdateMandatory(manifest):
            return MumboMandatoryUpdateNotice(
                version: manifest.version,
                minSupportedVersion: manifest.minSupportedVersion,
                isVoiceActiveDeferred: isDeferredForActiveCall
            )
        case let .readyToInstall(manifest, _, _, deferred) where isUpdateMandatory(manifest):
            return MumboMandatoryUpdateNotice(
                version: manifest.version,
                minSupportedVersion: manifest.minSupportedVersion,
                isVoiceActiveDeferred: deferred || isDeferredForActiveCall
            )
        case let .installing(manifest, version) where isUpdateMandatory(manifest):
            return MumboMandatoryUpdateNotice(
                version: version,
                minSupportedVersion: manifest.minSupportedVersion,
                isVoiceActiveDeferred: isDeferredForActiveCall
            )
        default:
            return nil
        }
    }

    public var isCurrentUpdateMandatory: Bool {
        mandatoryUpdateNotice != nil
    }

    /// Returns whether an automatic update check result should immediately present UI.
    /// Non-mandatory updates stay silent during active voice calls; mandatory hotfixes
    /// (`min_supported_version`) surface immediately without killing active audio.
    public static func shouldPresentUpdatePrompt(
        for result: UpdateCheckResult,
        isVoiceActive: Bool
    ) -> Bool {
        guard case let .updateAvailable(_, _, _, isMandatory) = result else {
            return false
        }
        return isMandatory || !isVoiceActive
    }

    public var isPeriodicCheckRunning: Bool {
        periodicScheduler.isRunning
    }

    /// Starts repeating foreground OTA staleness checks gated by `autoCheckForUpdatesEnabled`.
    public func startPeriodicChecks(
        initialDelaySeconds: TimeInterval = 2.0,
        isVoiceActiveProvider: @escaping @MainActor () -> Bool,
        onResult: (@MainActor (UpdateCheckResult) -> Void)? = nil,
        sleep: @escaping AppUpdateCheckScheduler.SleepOperation = AppUpdateCheckScheduler.defaultSleep
    ) {
        periodicScheduler.start(
            intervalSeconds: autoCheckIntervalSeconds,
            initialDelaySeconds: initialDelaySeconds,
            isEnabled: { [weak self] in
                self?.preferences.autoCheckForUpdatesEnabled ?? false
            },
            performCheck: { [weak self] in
                guard let self else { return }
                if let result = await self.checkForUpdatesIfStale(isVoiceActive: isVoiceActiveProvider()) {
                    onResult?(result)
                }
            },
            sleep: sleep
        )
    }

    /// Cancels any scheduled repeating OTA update checks.
    public func stopPeriodicChecks() {
        periodicScheduler.stop()
    }

    /// Runs an automatic check only when automatic checks are enabled, no request is
    /// already in flight, and at least `autoCheckIntervalSeconds` has elapsed since `lastCheckedAt`.
    @discardableResult
    public func checkForUpdatesIfStale(
        isVoiceActive: Bool = false,
        now: Date? = nil
    ) async -> UpdateCheckResult? {
        guard shouldRunAutomaticCheck(now: now) else {
            return nil
        }
        return await performCheck(manual: false, isVoiceActive: isVoiceActive, nowOverride: now)
    }

    /// Returns `true` only when no voice session is active.
    public func canApplyImmediately(isVoiceActive: Bool) -> Bool {
        !isVoiceActive
    }

    /// Resolves the effective HTTPS manifest URL from channel + optional custom manifest/mirror override.
    public func resolveManifestURL(
        channel: UpdateChannel? = nil,
        customManifestURL: String? = nil
    ) throws -> URL {
        let resolvedChannel = channel ?? preferences.updateChannel
        let rawCustom = (customManifestURL ?? preferences.customUpdateManifestURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if rawCustom.isEmpty {
            return resolvedChannel.defaultManifestURL
        }

        guard AppUpdateManifestValidator.isValidHTTPSURL(rawCustom) else {
            throw AppUpdateError.invalidURL(reason: "Custom manifest/mirror URL must use HTTPS without userinfo or whitespace.")
        }

        let candidateString: String
        let lowerPath = (URLComponents(string: rawCustom)?.path ?? "").lowercased()
        if lowerPath.hasSuffix(".json") {
            candidateString = rawCustom
        } else {
            let normalized = rawCustom.hasSuffix("/") ? rawCustom : "\(rawCustom)/"
            candidateString = "\(normalized)update-manifest.json"
        }

        guard AppUpdateManifestValidator.isValidHTTPSURL(candidateString),
              let url = URL(string: candidateString) else {
            throw AppUpdateError.invalidURL(reason: "Resolved manifest URL is invalid.")
        }
        return url
    }

    /// Returns whether an automatic background check should run at `now`.
    public func shouldRunAutomaticCheck(now: Date? = nil) -> Bool {
        guard preferences.autoCheckForUpdatesEnabled else { return false }
        let reference = now ?? nowProvider()
        guard let last = lastCheckedAt else { return true }
        return reference.timeIntervalSince(last) >= autoCheckIntervalSeconds
    }

    /// Checks for updates against the configured channel or custom HTTPS manifest URL.
    @discardableResult
    public func checkForUpdates(
        manual: Bool = true,
        isVoiceActive: Bool = false
    ) async -> UpdateCheckResult? {
        await performCheck(manual: manual, isVoiceActive: isVoiceActive, nowOverride: nil)
    }

    private func performCheck(
        manual: Bool,
        isVoiceActive: Bool,
        nowOverride: Date?
    ) async -> UpdateCheckResult? {
        if state.isBusy {
            return nil
        }

        let now = nowOverride ?? nowProvider()
        if !manual && !shouldRunAutomaticCheck(now: now) {
            return nil
        }

        activeChannel = preferences.updateChannel
        skippedVersion = preferences.skippedUpdateVersion
        state = .checking

        do {
            let manifestURL = try resolveManifestURL(
                channel: activeChannel,
                customManifestURL: preferences.customUpdateManifestURL
            )
            let rawData = try await transport.fetchManifest(
                from: manifestURL,
                maxBytes: AppUpdateDefaults.maxManifestSizeBytes
            )
            let manifest = try AppUpdateManifestValidator.parseAndValidate(data: rawData)

            lastCheckedAt = now
            preferences.lastUpdateCheckTimestamp = now.timeIntervalSince1970

            let currentSemver = SemanticVersion(parsing: currentVersion)
            let targetSemver = SemanticVersion(parsing: manifest.version)

            let isMandatory: Bool = {
                guard let currentSemver,
                      let minRaw = manifest.minSupportedVersion,
                      let minSemver = SemanticVersion(parsing: minRaw) else {
                    return false
                }
                return currentSemver < minSemver
            }()

            let isNewer: Bool
            if let currentSemver, let targetSemver {
                isNewer = targetSemver > currentSemver
            } else {
                // Non-SemVer dev/local builds display any valid manifest version only on manual check.
                isNewer = manual && manifest.version != currentVersion
            }

            guard isNewer || isMandatory else {
                isDeferredForActiveCall = false
                state = .upToDate(currentVersion: currentVersion, checkedAt: now)
                return .upToDate(
                    currentVersion: currentVersion,
                    latestVersion: manifest.version,
                    channel: manifest.channel
                )
            }

            if !manual && !isMandatory && preferences.skippedUpdateVersion == manifest.version {
                state = .upToDate(currentVersion: currentVersion, checkedAt: now)
                return .skipped(manifest: manifest, currentVersion: currentVersion)
            }

            guard let artifact = AppUpdateManifestValidator.selectArtifact(
                from: manifest,
                platform: platform,
                preferredArch: preferredArch
            ) else {
                state = .upToDate(currentVersion: currentVersion, checkedAt: now)
                return .unsupportedPlatform(manifest: manifest, currentVersion: currentVersion)
            }

            isDeferredForActiveCall = isVoiceActive
            state = .updateAvailable(
                manifest: manifest,
                artifact: artifact,
                currentVersion: currentVersion,
                isMandatory: isMandatory
            )
            return .updateAvailable(
                manifest: manifest,
                artifact: artifact,
                currentVersion: currentVersion,
                isMandatory: isMandatory
            )
        } catch is CancellationError {
            state = .idle
            return nil
        } catch {
            let message = Self.redactedErrorMessage(for: error)
            state = .failed(message: message, canRetry: true)
            return nil
        }
    }

    /// Starts downloading and SHA-256 verifying the artifact (macOS `in_app_replace` only).
    public func startDownload(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        isVoiceActive: Bool
    ) {
        activeDownloadTask?.cancel()
        activeDownloadTask = Task { @MainActor [weak self] in
            await self?.downloadAndVerifyUpdate(
                manifest: manifest,
                artifact: artifact,
                isVoiceActive: isVoiceActive
            )
        }
    }

    /// Downloads, verifies byte size + streaming SHA-256, extracts, and verifies the macOS bundle.
    public func downloadAndVerifyUpdate(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        isVoiceActive: Bool
    ) async {
        guard artifact.installMode == .inAppReplace else {
            state = .failed(
                message: AppUpdateError.unsupportedInstallMode(artifact.installMode).localizedDescription,
                canRetry: false
            )
            return
        }

        guard let filename = artifact.filename,
              AppUpdateManifestValidator.isValidSafeFilename(filename),
              let expectedSHA256 = artifact.sha256,
              VoiceModelValidation.isValidSHA256Hex(expectedSHA256),
              let expectedSize = artifact.sizeBytes,
              expectedSize >= 1,
              expectedSize <= AppUpdateDefaults.maxArtifactSizeBytes else {
            state = .failed(
                message: AppUpdateError.invalidManifest(
                    path: "/artifacts",
                    reason: "Missing valid integrity metadata."
                ).localizedDescription,
                canRetry: false
            )
            return
        }

        let rawOverride = preferences.customUpdateManifestURL
        let mirrorBase: String? = {
            guard !rawOverride.isEmpty else { return nil }
            let lowerPath = (URLComponents(string: rawOverride)?.path ?? "").lowercased()
            return lowerPath.hasSuffix(".json") ? nil : rawOverride
        }()
        let candidates = artifact.resolvedDownloadURLs(customMirrorBaseURL: mirrorBase)
        guard !candidates.isEmpty else {
            state = .failed(message: AppUpdateError.invalidURL(reason: "No valid HTTPS download URLs.").localizedDescription, canRetry: false)
            return
        }

        do {
            try fileManager.createDirectory(
                at: stagingRootURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            state = .failed(message: "Could not create private staging directory.", canRetry: true)
            return
        }

        let stagingFileURL = stagingRootURL.appendingPathComponent("download-\(UUID().uuidString)-\(filename)")
        state = .downloading(
            manifest: manifest,
            artifact: artifact,
            progress: 0,
            receivedBytes: 0,
            totalBytes: expectedSize
        )

        var lastError: Error?
        var succeededDownload = false

        for candidateURL in candidates {
            try? fileManager.removeItem(at: stagingFileURL)
            do {
                try await transport.downloadFile(
                    from: candidateURL,
                    to: stagingFileURL,
                    maxBytes: min(AppUpdateDefaults.maxArtifactSizeBytes, expectedSize)
                ) { [weak self] received, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.state {
                            let fraction = expectedSize > 0
                                ? min(1.0, max(0.0, Double(received) / Double(expectedSize)))
                                : 0.0
                            self.state = .downloading(
                                manifest: manifest,
                                artifact: artifact,
                                progress: fraction,
                                receivedBytes: received,
                                totalBytes: expectedSize
                            )
                        }
                    }
                }
                succeededDownload = true
                break
            } catch is CancellationError {
                try? fileManager.removeItem(at: stagingFileURL)
                state = .updateAvailable(
                    manifest: manifest,
                    artifact: artifact,
                    currentVersion: currentVersion,
                    isMandatory: isUpdateMandatory(manifest)
                )
                return
            } catch {
                try? fileManager.removeItem(at: stagingFileURL)
                lastError = error
            }
        }

        guard succeededDownload else {
            try? fileManager.removeItem(at: stagingFileURL)
            state = .failed(
                message: Self.redactedErrorMessage(for: lastError ?? AppUpdateError.downloadFailed(message: "All mirrors failed.")),
                canRetry: true
            )
            return
        }

        state = .verifying(manifest: manifest, artifact: artifact)

        do {
            let attrs = try fileManager.attributesOfItem(atPath: stagingFileURL.path)
            let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            guard actualSize == expectedSize else {
                throw AppUpdateError.sizeMismatch(expectedBytes: expectedSize, actualBytes: actualSize)
            }

            let actualSHA256 = try MumboSHA256.hexDigest(ofFileAt: stagingFileURL)
            guard actualSHA256 == expectedSHA256 else {
                throw AppUpdateError.checksumMismatch(expected: expectedSHA256, actual: actualSHA256)
            }

            let stagedBundle = try await installer.prepareStagedBundle(
                from: stagingFileURL,
                format: artifact.format,
                stagingDirectory: stagingRootURL
            )
            try await installer.verifyBundle(
                at: stagedBundle,
                expectedBundleIdentifier: expectedBundleIdentifier
            )

            try? fileManager.removeItem(at: stagingFileURL)
            isDeferredForActiveCall = isVoiceActive
            state = .readyToInstall(
                manifest: manifest,
                artifact: artifact,
                stagedBundleURL: stagedBundle,
                deferredForActiveCall: isVoiceActive
            )
        } catch is CancellationError {
            try? fileManager.removeItem(at: stagingFileURL)
            state = .idle
        } catch {
            try? fileManager.removeItem(at: stagingFileURL)
            state = .failed(message: Self.redactedErrorMessage(for: error), canRetry: true)
        }
    }

    /// Cancels an active download and preserves the update-available state when possible.
    public func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
    }

    /// Schedules the detached swap-and-relaunch helper. Blocks unprompted install during active voice calls.
    public func applyPreparedUpdate(
        isVoiceActive: Bool,
        userConfirmedInterruptingCall: Bool = false
    ) throws {
        guard case let .readyToInstall(manifest, artifact, stagedBundleURL, _) = state else {
            return
        }
        guard !isVoiceActive || userConfirmedInterruptingCall else {
            isDeferredForActiveCall = true
            state = .readyToInstall(
                manifest: manifest,
                artifact: artifact,
                stagedBundleURL: stagedBundleURL,
                deferredForActiveCall: true
            )
            throw AppUpdateError.activeCallBlockingInstall
        }
        guard let targetBundleURL else {
            state = .failed(message: "Unable to determine installed application bundle location.", canRetry: false)
            throw AppUpdateError.swapPlanningFailed(reason: "Target bundle URL unavailable.")
        }

        state = .installing(manifest: manifest, version: manifest.version)
        do {
            try installer.scheduleSwapAndRelaunch(
                stagedBundleURL: stagedBundleURL,
                targetBundleURL: targetBundleURL,
                currentPID: ProcessInfo.processInfo.processIdentifier
            )
            requestTerminationHandler()
        } catch {
            state = .failed(message: Self.redactedErrorMessage(for: error), canRetry: true)
            throw error
        }
    }

    /// Updates the deferred banner flag when voice state changes while a staged update is ready.
    public func syncVoiceActiveState(_ isVoiceActive: Bool) {
        isDeferredForActiveCall = isVoiceActive
        if case let .readyToInstall(manifest, artifact, stagedBundleURL, deferred) = state,
           deferred != isVoiceActive {
            state = .readyToInstall(
                manifest: manifest,
                artifact: artifact,
                stagedBundleURL: stagedBundleURL,
                deferredForActiveCall: isVoiceActive
            )
        }
    }

    /// Validates and opens an external release/App Store link (iOS/iPadOS `external_release_link`).
    @discardableResult
    public func openReleaseLink(for artifact: UpdateArtifact) -> Bool {
        guard AppUpdateManifestValidator.isValidHTTPSURL(artifact.url),
              let url = URL(string: artifact.url) else {
            state = .failed(message: AppUpdateError.externalLinkRejected.localizedDescription, canRetry: false)
            return false
        }
        return openExternalURLHandler(url)
    }

    /// Persists the currently offered update version as skipped for automatic checks.
    /// Mandatory hotfixes (`currentVersion < min_supported_version`) cannot be skipped.
    public func skipCurrentUpdate() {
        switch state {
        case let .updateAvailable(manifest, _, _, isMandatory) where !isMandatory:
            preferences.skippedUpdateVersion = manifest.version
            skippedVersion = manifest.version
            state = .idle
        case let .readyToInstall(manifest, _, stagedBundleURL, _) where !isUpdateMandatory(manifest):
            try? fileManager.removeItem(at: stagedBundleURL)
            preferences.skippedUpdateVersion = manifest.version
            skippedVersion = manifest.version
            state = .idle
        default:
            break
        }
    }

    /// Clears a skipped version preference so future automatic checks will surface it again.
    public func clearSkippedVersion() {
        preferences.skippedUpdateVersion = nil
        skippedVersion = nil
    }

    public func resetState() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        periodicScheduler.stop()
        isDeferredForActiveCall = false
        state = .idle
    }

    /// For tests and SwiftUI previews: directly sets state without network calls.
    public func applyPreviewState(_ newState: UpdateInstallState) {
        state = newState
        if case let .readyToInstall(_, _, _, deferred) = newState {
            isDeferredForActiveCall = deferred
        }
    }

    // MARK: - Formatting & Redaction Helpers

    nonisolated public static func redactedURLSummary(_ raw: String) -> String {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme,
              let host = components.host else {
            return "<invalid-url>"
        }
        let path = components.path.isEmpty ? "" : components.path
        return "\(scheme)://\(host)\(path)"
    }

    nonisolated public static func redactSensitiveText(_ raw: String) -> String {
        var sanitized = raw
        // Strip query strings / fragments from any embedded URLs so tokens never leak into UI error copy.
        if let regex = try? NSRegularExpression(pattern: #"https?://[^\s?#"']+[?#][^\s"']*"#) {
            let range = NSRange(sanitized.startIndex..., in: sanitized)
            let matches = regex.matches(in: sanitized, range: range).reversed()
            for match in matches {
                if let swiftRange = Range(match.range, in: sanitized) {
                    let full = String(sanitized[swiftRange])
                    let stripped = full.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? "<url>"
                    sanitized.replaceSubrange(swiftRange, with: stripped)
                }
            }
        }
        if sanitized.count > 240 {
            sanitized = String(sanitized.prefix(240)) + "…"
        }
        return sanitized
    }

    nonisolated public static func redactedErrorMessage(for error: Error) -> String {
        if let updateError = error as? AppUpdateError {
            return updateError.localizedDescription
        }
        return redactSensitiveText(error.localizedDescription)
    }

    nonisolated public static func formattedByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }

    private func isUpdateMandatory(_ manifest: UpdateManifest) -> Bool {
        guard let currentSemver = SemanticVersion(parsing: currentVersion),
              let minRaw = manifest.minSupportedVersion,
              let minSemver = SemanticVersion(parsing: minRaw) else {
            return false
        }
        return currentSemver < minSemver
    }

    /// Concise redacted summary of update state suitable for diagnostic bundle exports
    /// (strips query strings/fragments and secrets).
    public func redactedDiagnosticsSummary() -> String {
        let raw: String
        switch state {
        case .idle: raw = "idle"
        case .checking: raw = "checking"
        case let .upToDate(version, _): raw = "up_to_date(\(version))"
        case let .updateAvailable(manifest, _, _, isMandatory):
            raw = isMandatory ? "update_available_mandatory(\(manifest.version))" : "update_available(\(manifest.version))"
        case let .downloading(manifest, _, progress, _, _):
            raw = "downloading(\(manifest.version),\(Int((progress * 100).rounded()))%)"
        case let .verifying(manifest, _): raw = "verifying(\(manifest.version))"
        case let .readyToInstall(manifest, _, _, deferred):
            raw = deferred ? "ready_to_install_deferred(\(manifest.version))" : "ready_to_install(\(manifest.version))"
        case let .installing(_, version): raw = "installing(\(version))"
        case let .failed(message, _): raw = "failed(\(message))"
        }
        return MumboDiagnosticsExporter.doubleRedactText(raw)
    }

    nonisolated public static func defaultTargetBundleURL() -> URL? {
        #if os(macOS)
        let url = Bundle.main.bundleURL
        return url.pathExtension == "app" ? url : nil
        #else
        return nil
        #endif
    }
}
