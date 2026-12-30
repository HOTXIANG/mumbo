import Foundation

/// Severity levels for structured client diagnostics logging, ordered strictly
/// from most verbose (`.verbose`) to highest severity (`.error`).
public enum MumboLogLevel: Int, Comparable, Codable, CaseIterable, Identifiable, Sendable {
    case verbose = 0
    case debug = 1
    case info = 2
    case warning = 3
    case error = 4

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .verbose: return "verbose"
        case .debug: return "debug"
        case .info: return "info"
        case .warning: return "warning"
        case .error: return "error"
        }
    }

    public var displayName: String {
        switch self {
        case .verbose: return "Verbose"
        case .debug: return "Debug"
        case .info: return "Info"
        case .warning: return "Warning"
        case .error: return "Error"
        }
    }

    public init?(parsing rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "verbose":
            self = .verbose
        case "debug":
            self = .debug
        case "info":
            self = .info
        case "warning":
            self = .warning
        case "error":
            self = .error
        default:
            return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = Self(parsing: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid MumboLogLevel value: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(label)
    }

    public static func < (lhs: MumboLogLevel, rhs: MumboLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Functional categories for structured client diagnostics logging.
public enum MumboLogCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case session
    case transport
    case audio
    case rack
    case network
    case ui
    case mcp
    case security

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .session: return "Session"
        case .transport: return "Transport"
        case .audio: return "Audio"
        case .rack: return "Audio Rack"
        case .network: return "Network"
        case .ui: return "UI"
        case .mcp: return "MCP"
        case .security: return "Security"
        }
    }

    public init?(parsing rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.init(rawValue: normalized)
    }
}

/// Resolves effective minimum log levels per category using strict precedence:
/// `environment > localOverride > defaultLevel`.
///
/// All environment lookups read exclusively from the injected `environment`
/// dictionary and never access `ProcessInfo` implicitly.
public struct MumboLogPolicy: Equatable, Sendable {
    public static let globalEnvironmentKey = "MUMBO_LOG_LEVEL"
    public static let categoryEnvironmentPrefix = "MUMBO_LOG_CATEGORY_"

    public var defaultLevel: MumboLogLevel
    public var localDefaultLevel: MumboLogLevel?
    public var localCategoryOverrides: [MumboLogCategory: MumboLogLevel]
    public var environment: [String: String]

    public init(
        defaultLevel: MumboLogLevel = .info,
        localDefaultLevel: MumboLogLevel? = nil,
        localCategoryOverrides: [MumboLogCategory: MumboLogLevel] = [:],
        environment: [String: String] = [:]
    ) {
        self.defaultLevel = defaultLevel
        self.localDefaultLevel = localDefaultLevel
        self.localCategoryOverrides = localCategoryOverrides
        self.environment = environment
    }

    public static func environmentKey(for category: MumboLogCategory) -> String {
        "\(categoryEnvironmentPrefix)\(category.rawValue.uppercased())"
    }

    public func effectiveLevel(for category: MumboLogCategory) -> MumboLogLevel {
        if let rawEnvCategory = environment[Self.environmentKey(for: category)],
           let envCategoryLevel = MumboLogLevel(parsing: rawEnvCategory) {
            return envCategoryLevel
        }
        if let rawEnvGlobal = environment[Self.globalEnvironmentKey],
           let envGlobalLevel = MumboLogLevel(parsing: rawEnvGlobal) {
            return envGlobalLevel
        }
        if let localCategoryLevel = localCategoryOverrides[category] {
            return localCategoryLevel
        }
        if let localDefaultLevel {
            return localDefaultLevel
        }
        return defaultLevel
    }

    public func shouldLog(level: MumboLogLevel, category: MumboLogCategory) -> Bool {
        level >= effectiveLevel(for: category)
    }

    public func hasEnvironmentOverride(for category: MumboLogCategory) -> Bool {
        if let rawEnvCategory = environment[Self.environmentKey(for: category)],
           MumboLogLevel(parsing: rawEnvCategory) != nil {
            return true
        }
        if let rawEnvGlobal = environment[Self.globalEnvironmentKey],
           MumboLogLevel(parsing: rawEnvGlobal) != nil {
            return true
        }
        return false
    }

    public mutating func setLocalCategoryOverride(_ level: MumboLogLevel?, for category: MumboLogCategory) {
        if let level {
            localCategoryOverrides[category] = level
        } else {
            localCategoryOverrides.removeValue(forKey: category)
        }
    }

    public mutating func resetLocalOverrides() {
        localDefaultLevel = nil
        localCategoryOverrides = [:]
    }
}

/// Deterministic, pure `Foundation` secret redactor for log messages and metadata.
///
/// Sensitive dictionary values and inline secret fragments are replaced with
/// `"<redacted>"` before entries enter memory or exported diagnostics.
public enum MumboLogRedactor {
    public static let redactedValue = "<redacted>"

    public static let sensitiveKeys: Set<String> = [
        "token",
        "jwt",
        "password",
        "passphrase",
        "channel_password",
        "server_password",
        "secret",
        "client_secret",
        "authorization",
        "bearer",
        "api_key",
        "apikey",
        "x_api_key",
        "access_token",
        "refresh_token",
        "session_token",
        "auth_token",
        "id_token",
        "cookie",
        "set_cookie",
        "livekit_api_secret",
        "mumbo_mcp_auth_token",
        "peer_id",
        "dm_body",
        "message_body",
        "body",
        "content"
    ]

    // Precompiled thread-safe regexes for inline secret detection (failable; never traps).
    private static let authSchemePattern = #"(?i)\b(Bearer|Basic)\s+([^\s,;\"'<>\])]+)"#
    private static let urlCredentialsPattern = #"(?i)(https?|wss?)://([^/\s:@]+):([^/\s@]+)@"#
    private static let jwtPattern = #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])"#
    // Longer keys come first so compound names match cleanly before shorter prefixes.
    private static let keyValuePattern = #"(?i)(?<![A-Za-z0-9_])(livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|channel[_-]password|server[_-]password|client[_-]secret|session[_-]token|refresh[_-]token|access[_-]token|auth[_-]token|message[_-]body|x[_-]api[_-]key|set[_-]cookie|id[_-]token|passphrase|dm[_-]body|api[_-]?key|password|peer[_-]id|content|cookie|secret|token|jwt|body)(\s*=\s*)("[^"]*"|'[^']*'|[^\s&,;\"'<>\])]+)"#
    // Matches JSON-like or header-like `key: value` fragments (excluding `Authorization`,
    // which is handled by `authSchemeRegex` so `Authorization: Bearer <redacted>` stays readable).
    private static let colonKeyValuePattern = #"(?i)(?<![A-Za-z0-9_])(["']?(?:livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|channel[_-]password|server[_-]password|client[_-]secret|session[_-]token|refresh[_-]token|access[_-]token|auth[_-]token|message[_-]body|x[_-]api[_-]key|set[_-]cookie|id[_-]token|passphrase|dm[_-]body|api[_-]?key|password|peer[_-]id|content|cookie|secret|token|jwt|body)["']?)(\s*:\s*)("[^"]*"|'[^']*'|[^\s&,;\"'<>\])]+)"#

    private static let authSchemeRegex = makeRegex(authSchemePattern)
    private static let urlCredentialsRegex = makeRegex(urlCredentialsPattern)
    private static let jwtRegex = makeRegex(jwtPattern)
    private static let keyValueRegex = makeRegex(keyValuePattern)
    private static let colonKeyValueRegex = makeRegex(colonKeyValuePattern)

    /// Returns whether every built-in redaction regex compiled successfully.
    static var allBuiltInPatternsCompiled: Bool {
        authSchemeRegex != nil &&
            urlCredentialsRegex != nil &&
            jwtRegex != nil &&
            keyValueRegex != nil &&
            colonKeyValueRegex != nil
    }

    public static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = key
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        return sensitiveKeys.contains(normalized)
    }

    public static func redactMessage(_ message: String) -> String {
        guard !message.isEmpty else { return message }
        var result = message
        result = replaceCaptureGroup(in: result, regex: authSchemeRegex, groupIndex: 2, replacement: redactedValue)
        result = replaceCaptureGroup(in: result, regex: urlCredentialsRegex, groupIndex: 3, replacement: redactedValue)
        result = replaceKeyValueSecrets(in: result, regex: keyValueRegex)
        result = replaceKeyValueSecrets(in: result, regex: colonKeyValueRegex)
        result = replaceMatches(in: result, regex: jwtRegex, replacement: redactedValue)
        return result
    }

    public static func redactMetadata(_ metadata: [String: String]) -> [String: String] {
        guard !metadata.isEmpty else { return [:] }
        var sanitized = [String: String](minimumCapacity: metadata.count)
        for (key, value) in metadata {
            if isSensitiveKey(key) {
                sanitized[key] = redactedValue
            } else {
                sanitized[key] = redactMessage(value)
            }
        }
        return sanitized
    }

    public static func redact(_ entry: MumboLogEntry) -> MumboLogEntry {
        MumboLogEntry(
            sequenceID: entry.sequenceID,
            timestampISO8601: entry.timestampISO8601,
            level: entry.level,
            category: entry.category,
            message: redactMessage(entry.message),
            metadata: redactMetadata(entry.metadata)
        )
    }

    /// Failable regex helper; never traps at runtime if a pattern fails to compile.
    static func makeRegex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [])
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression?,
        replacement: String
    ) -> String {
        guard let regex else { return text }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private static func replaceCaptureGroup(
        in text: String,
        regex: NSRegularExpression?,
        groupIndex: Int,
        replacement: String
    ) -> String {
        guard let regex else { return text }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges > groupIndex else { continue }
            let valueRange = match.range(at: groupIndex)
            guard valueRange.location != NSNotFound else { continue }
            mutable.replaceCharacters(in: valueRange, with: replacement)
        }
        return mutable as String
    }

    private static func replaceKeyValueSecrets(
        in text: String,
        regex: NSRegularExpression?
    ) -> String {
        guard let regex else { return text }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges >= 4 else { continue }
            let valueRange = match.range(at: 3)
            let rawValue = nsText.substring(with: valueRange)
            let replacement: String
            if rawValue.count >= 2, rawValue.hasPrefix("\""), rawValue.hasSuffix("\"") {
                replacement = "\"\(redactedValue)\""
            } else if rawValue.count >= 2, rawValue.hasPrefix("'"), rawValue.hasSuffix("'") {
                replacement = "'\(redactedValue)'"
            } else {
                replacement = redactedValue
            }
            mutable.replaceCharacters(in: valueRange, with: replacement)
        }
        return mutable as String
    }
}

/// A single structured, redacted diagnostics log record.
public struct MumboLogEntry: Codable, Equatable, Identifiable, Sendable {
    public let sequenceID: UInt64
    public let timestampISO8601: String
    public let level: MumboLogLevel
    public let category: MumboLogCategory
    public let message: String
    public let metadata: [String: String]

    public var id: UInt64 { sequenceID }

    enum CodingKeys: String, CodingKey {
        case sequenceID = "sequence_id"
        case timestampISO8601 = "timestamp"
        case level
        case category
        case message
        case metadata
    }

    public init(
        sequenceID: UInt64,
        timestampISO8601: String,
        level: MumboLogLevel,
        category: MumboLogCategory,
        message: String,
        metadata: [String: String] = [:]
    ) {
        self.sequenceID = sequenceID
        self.timestampISO8601 = timestampISO8601
        self.level = level
        self.category = category
        self.message = message
        self.metadata = metadata
    }
}

/// Thread-safe, bounded in-memory ring buffer for structured diagnostics logs.
///
/// Redaction runs synchronously **before** entries are stored so raw secrets
/// never enter memory.
public final class MumboDiagnosticsLogBuffer: @unchecked Sendable {
    public static let defaultCapacity = 512
    public static let shared = MumboDiagnosticsLogBuffer()

    public let capacity: Int

    private let lock = NSLock()
    private let initialPolicy: MumboLogPolicy
    private var activePolicy: MumboLogPolicy
    private let timestampProvider: @Sendable () -> Date
    private let isoFormatter: ISO8601DateFormatter

    private var ring: [MumboLogEntry?]
    private var writeIndex: Int = 0
    private var entryCount: Int = 0
    private var nextSequenceID: UInt64 = 1

    public init(
        capacity: Int = MumboDiagnosticsLogBuffer.defaultCapacity,
        policy: MumboLogPolicy = MumboLogPolicy(),
        timestampProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let clampedCapacity = max(1, capacity)
        self.capacity = clampedCapacity
        self.initialPolicy = policy
        self.activePolicy = policy
        self.timestampProvider = timestampProvider
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
        self.ring = Array(repeating: nil, count: clampedCapacity)
    }

    public var policy: MumboLogPolicy {
        lock.lock()
        defer { lock.unlock() }
        return activePolicy
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entryCount
    }

    public func setPolicy(_ policy: MumboLogPolicy) {
        lock.lock()
        defer { lock.unlock() }
        activePolicy = policy
    }

    public func resetPolicy() {
        lock.lock()
        defer { lock.unlock() }
        activePolicy = initialPolicy
    }

    public func setLocalDefaultLevel(_ level: MumboLogLevel?) {
        lock.lock()
        defer { lock.unlock() }
        activePolicy.localDefaultLevel = level
    }

    public func setLocalCategoryOverride(_ level: MumboLogLevel?, for category: MumboLogCategory) {
        lock.lock()
        defer { lock.unlock() }
        activePolicy.setLocalCategoryOverride(level, for: category)
    }

    public func applyLocalPreferences(
        defaultLevel: MumboLogLevel,
        categoryOverrides: [MumboLogCategory: MumboLogLevel]
    ) {
        lock.lock()
        defer { lock.unlock() }
        activePolicy.localDefaultLevel = defaultLevel
        activePolicy.localCategoryOverrides = categoryOverrides
    }

    public func resetLocalPolicyOverrides() {
        lock.lock()
        defer { lock.unlock() }
        activePolicy.resetLocalOverrides()
    }

    public func exportPlainText(
        exporter: MumboDiagnosticsExporter = MumboDiagnosticsExporter(),
        minLevel: MumboLogLevel? = nil,
        category: MumboLogCategory? = nil,
        limit: Int? = nil
    ) -> String {
        exporter.exportPlainText(entries: entries(minLevel: minLevel, category: category, limit: limit))
    }

    public func exportJSONL(
        exporter: MumboDiagnosticsExporter = MumboDiagnosticsExporter(),
        minLevel: MumboLogLevel? = nil,
        category: MumboLogCategory? = nil,
        limit: Int? = nil
    ) throws -> String {
        try exporter.exportJSONL(entries: entries(minLevel: minLevel, category: category, limit: limit))
    }

    /// Evaluates the active policy, redacts `message` and `metadata`, and appends
    /// the sanitized entry to the ring buffer. Returns `nil` when filtered out.
    @discardableResult
    public func log(
        level: MumboLogLevel,
        category: MumboLogCategory,
        message: String,
        metadata: [String: String] = [:]
    ) -> MumboLogEntry? {
        lock.lock()
        defer { lock.unlock() }

        guard activePolicy.shouldLog(level: level, category: category) else {
            return nil
        }

        // Security invariant: redact before creating or storing the entry in memory.
        let sanitizedMessage = MumboLogRedactor.redactMessage(message)
        let sanitizedMetadata = MumboLogRedactor.redactMetadata(metadata)

        let entry = MumboLogEntry(
            sequenceID: nextSequenceID,
            timestampISO8601: isoFormatter.string(from: timestampProvider()),
            level: level,
            category: category,
            message: sanitizedMessage,
            metadata: sanitizedMetadata
        )
        nextSequenceID += 1

        ring[writeIndex] = entry
        writeIndex = (writeIndex + 1) % capacity
        if entryCount < capacity {
            entryCount += 1
        }
        return entry
    }

    /// Returns stored entries ordered oldest-to-newest, optionally filtered by
    /// minimum level, category, and maximum count (keeping the most recent `limit`).
    public func entries(
        minLevel: MumboLogLevel? = nil,
        category: MumboLogCategory? = nil,
        limit: Int? = nil
    ) -> [MumboLogEntry] {
        lock.lock()
        defer { lock.unlock() }

        if let limit, limit <= 0 {
            return []
        }

        let start = entryCount < capacity ? 0 : writeIndex
        var filtered: [MumboLogEntry] = []
        filtered.reserveCapacity(entryCount)

        for offset in 0..<entryCount {
            let idx = (start + offset) % capacity
            guard let entry = ring[idx] else { continue }
            if let minLevel, entry.level < minLevel {
                continue
            }
            if let category, entry.category != category {
                continue
            }
            filtered.append(entry)
        }

        if let limit, filtered.count > limit {
            return Array(filtered.suffix(limit))
        }
        return filtered
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        ring = Array(repeating: nil, count: capacity)
        writeIndex = 0
        entryCount = 0
    }
}

/// Metadata header emitted at the top of diagnostics exports.
public struct MumboDiagnosticsHeader: Codable, Equatable, Sendable {
    public let platform: String
    public let appVersion: String
    public let exportedAt: String
    public let entryCount: Int

    enum CodingKeys: String, CodingKey {
        case platform
        case appVersion = "app_version"
        case exportedAt = "exported_at"
        case entryCount = "entry_count"
    }

    public init(
        platform: String,
        appVersion: String,
        exportedAt: String,
        entryCount: Int
    ) {
        self.platform = platform
        self.appVersion = appVersion
        self.exportedAt = exportedAt
        self.entryCount = entryCount
    }
}

/// Caller-supplied runtime metadata bundled into a 1-click redacted diagnostic export.
public struct MumboDiagnosticsBundleInput: Equatable, Sendable {
    public var buildNumber: String
    public var osVersion: String
    public var safeModeActive: Bool
    public var crashLoopCount: Int
    public var updateChannel: String
    public var lastUpdateCheckAt: String?
    public var updateStateSummary: String

    public init(
        buildNumber: String = "0",
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        safeModeActive: Bool = false,
        crashLoopCount: Int = 0,
        updateChannel: String = "stable",
        lastUpdateCheckAt: String? = nil,
        updateStateSummary: String = "idle"
    ) {
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.safeModeActive = safeModeActive
        self.crashLoopCount = max(0, crashLoopCount)
        self.updateChannel = updateChannel
        self.lastUpdateCheckAt = lastUpdateCheckAt
        self.updateStateSummary = updateStateSummary
    }
}

/// Sanitized metadata block emitted at the top of a redacted diagnostic bundle JSON file.
public struct MumboDiagnosticsBundleMetadata: Codable, Equatable, Sendable {
    public let platform: String
    public let appVersion: String
    public let buildNumber: String
    public let osVersion: String
    public let exportedAt: String
    public let safeModeActive: Bool
    public let crashLoopCount: Int
    public let updateChannel: String
    public let lastUpdateCheckAt: String?
    public let updateStateSummary: String
    public let entryCount: Int
    public let hasCrashBreadcrumb: Bool

    enum CodingKeys: String, CodingKey {
        case platform
        case appVersion = "app_version"
        case buildNumber = "build_number"
        case osVersion = "os_version"
        case exportedAt = "exported_at"
        case safeModeActive = "safe_mode_active"
        case crashLoopCount = "crash_loop_count"
        case updateChannel = "update_channel"
        case lastUpdateCheckAt = "last_update_check_at"
        case updateStateSummary = "update_state_summary"
        case entryCount = "entry_count"
        case hasCrashBreadcrumb = "has_crash_breadcrumb"
    }
}

/// Structured, double-redacted diagnostic bundle export (pure `Foundation`, zero subprocesses).
public struct MumboDiagnosticsBundle: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let metadata: MumboDiagnosticsBundleMetadata
    public let crashBreadcrumb: MumboCrashBreadcrumb?
    public let entries: [MumboLogEntry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case metadata
        case crashBreadcrumb = "crash_breadcrumb"
        case entries
    }
}

/// Zero-dependency pure `Foundation` exporter producing redacted JSON Lines,
/// structured JSON diagnostic bundles, and readable plain text without invoking
/// external subprocesses.
public struct MumboDiagnosticsExporter: Sendable {
    private static let urlQueryFragmentRegex = MumboLogRedactor.makeRegex(
        #"https?://[^\s?#"']+[?#][^\s"']*"#
    )
    private static let wsQueryFragmentRegex = MumboLogRedactor.makeRegex(
        #"wss?://[^\s?#"']+[?#][^\s"']*"#
    )

    public let platform: String
    public let appVersion: String
    private let timestampProvider: @Sendable () -> Date

    public init(
        platform: String = "apple",
        appVersion: String = "dev",
        timestampProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.platform = platform
        self.appVersion = appVersion
        self.timestampProvider = timestampProvider
    }

    /// Strips query strings and fragments from embedded HTTP(S)/WS(S) URLs so tokens
    /// and custom manifest parameters never leak into crash breadcrumbs or exported bundles.
    public static func stripURLQueryAndFragment(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var output = raw
        for regex in [urlQueryFragmentRegex, wsQueryFragmentRegex] {
            guard let regex else { continue }
            let ns = output as NSString
            let matches = regex.matches(in: output, options: [], range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let mutable = NSMutableString(string: output)
            for match in matches.reversed() {
                let full = ns.substring(with: match.range)
                let stripped = full.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? "<url>"
                mutable.replaceCharacters(in: match.range, with: stripped)
            }
            output = mutable as String
        }
        return output
    }

    /// Applies defense-in-depth double redaction (URL query stripping + `MumboLogRedactor`).
    public static func doubleRedactText(_ raw: String) -> String {
        let pass1 = MumboLogRedactor.redactMessage(stripURLQueryAndFragment(raw))
        return MumboLogRedactor.redactMessage(stripURLQueryAndFragment(pass1))
    }

    /// Builds a double-redacted diagnostic bundle combining metadata, optional crash
    /// breadcrumb, and filtered ring-buffer entries.
    public func makeRedactedBundle(
        entries: [MumboLogEntry],
        metadata input: MumboDiagnosticsBundleInput,
        crashBreadcrumb: MumboCrashBreadcrumb? = nil
    ) -> MumboDiagnosticsBundle {
        let sanitizedEntries: [MumboLogEntry] = entries.map { raw in
            let first = MumboLogRedactor.redact(raw)
            let secondMessage = Self.doubleRedactText(first.message)
            var secondMeta = [String: String](minimumCapacity: first.metadata.count)
            for (k, v) in first.metadata {
                if MumboLogRedactor.isSensitiveKey(k) {
                    secondMeta[k] = MumboLogRedactor.redactedValue
                } else {
                    secondMeta[k] = Self.doubleRedactText(v)
                }
            }
            return MumboLogEntry(
                sequenceID: first.sequenceID,
                timestampISO8601: Self.doubleRedactText(first.timestampISO8601),
                level: first.level,
                category: first.category,
                message: secondMessage,
                metadata: secondMeta
            )
        }

        let sanitizedBreadcrumb = crashBreadcrumb?.redacted().redacted()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let bundleMetadata = MumboDiagnosticsBundleMetadata(
            platform: Self.doubleRedactText(platform),
            appVersion: Self.doubleRedactText(appVersion),
            buildNumber: Self.doubleRedactText(input.buildNumber),
            osVersion: Self.doubleRedactText(input.osVersion),
            exportedAt: formatter.string(from: timestampProvider()),
            safeModeActive: input.safeModeActive,
            crashLoopCount: max(0, input.crashLoopCount),
            updateChannel: Self.doubleRedactText(input.updateChannel),
            lastUpdateCheckAt: input.lastUpdateCheckAt.map(Self.doubleRedactText),
            updateStateSummary: Self.doubleRedactText(input.updateStateSummary),
            entryCount: sanitizedEntries.count,
            hasCrashBreadcrumb: sanitizedBreadcrumb != nil
        )

        return MumboDiagnosticsBundle(
            schemaVersion: 1,
            metadata: bundleMetadata,
            crashBreadcrumb: sanitizedBreadcrumb,
            entries: sanitizedEntries
        )
    }

    /// Encodes a double-redacted diagnostic bundle as formatted UTF-8 JSON.
    public func exportBundleJSON(
        entries: [MumboLogEntry],
        metadata input: MumboDiagnosticsBundleInput,
        crashBreadcrumb: MumboCrashBreadcrumb? = nil
    ) throws -> String {
        let bundle = makeRedactedBundle(
            entries: entries,
            metadata: input,
            crashBreadcrumb: crashBreadcrumb
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(bundle)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return json
    }

    /// Exports a metadata header line followed by one JSON object per redacted entry.
    public func exportJSONL(entries: [MumboLogEntry]) throws -> String {
        let sanitizedEntries = entries.map(MumboLogRedactor.redact)
        let header = makeHeader(entryCount: sanitizedEntries.count)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        var lines: [String] = []
        lines.reserveCapacity(sanitizedEntries.count + 1)

        let headerData = try encoder.encode(header)
        guard let headerLine = String(data: headerData, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        lines.append(headerLine)

        for entry in sanitizedEntries {
            let entryData = try encoder.encode(entry)
            guard let entryLine = String(data: entryData, encoding: .utf8) else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            lines.append(entryLine)
        }

        return lines.joined(separator: "\n")
    }

    /// Exports a human-readable metadata header followed by redacted single-line entries.
    public func exportPlainText(entries: [MumboLogEntry]) -> String {
        let sanitizedEntries = entries.map(MumboLogRedactor.redact)
        let header = makeHeader(entryCount: sanitizedEntries.count)

        var lines: [String] = [
            "Mumbo Diagnostics Export",
            "Platform: \(header.platform)",
            "App Version: \(header.appVersion)",
            "Exported At: \(header.exportedAt)",
            "Entry Count: \(header.entryCount)",
            "---"
        ]
        lines.reserveCapacity(sanitizedEntries.count + 6)

        for entry in sanitizedEntries {
            let safeMessage = Self.flattenNewlines(entry.message)
            var line = "#\(entry.sequenceID) [\(entry.timestampISO8601)] [\(entry.level.label.uppercased())] [\(entry.category.rawValue)] \(safeMessage)"
            if !entry.metadata.isEmpty {
                let pairs = entry.metadata.keys.sorted().map { key in
                    "\(key)=\(Self.flattenNewlines(entry.metadata[key] ?? ""))"
                }
                line += " {\(pairs.joined(separator: ", "))}"
            }
            lines.append(line)
        }

        return lines.joined(separator: "\n")
    }

    private func makeHeader(entryCount: Int) -> MumboDiagnosticsHeader {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return MumboDiagnosticsHeader(
            platform: MumboLogRedactor.redactMessage(platform),
            appVersion: MumboLogRedactor.redactMessage(appVersion),
            exportedAt: formatter.string(from: timestampProvider()),
            entryCount: entryCount
        )
    }

    private static func flattenNewlines(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}
