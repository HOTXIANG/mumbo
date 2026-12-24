import Foundation

// MARK: - Server URL Normalization

/// Redacted validation errors thrown by `MumboServerURLNormalizer`.
/// Error descriptions never echo raw URLs, hosts, usernames, or passwords.
public enum MumboServerURLNormalizationError: Error, LocalizedError, Equatable, Sendable {
    case emptyURL
    case invalidURL
    case unsupportedScheme
    case missingHost
    case embeddedUserInfo
    case invalidPort

    public var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "Server URL must not be empty"
        case .invalidURL:
            return "Server URL is malformed"
        case .unsupportedScheme:
            return "Server URL must use http or https"
        case .missingHost:
            return "Server URL must include a host"
        case .embeddedUserInfo:
            return "Server URL must not contain embedded userinfo or credentials"
        case .invalidPort:
            return "Server URL contains an invalid port"
        }
    }
}

/// Validates and canonicalizes `http`/`https` control-plane base URLs.
public enum MumboServerURLNormalizer {
    private static let allowedSchemes: Set<String> = ["http", "https"]

    /// Validates `rawURLString` and returns its normalized `URL`.
    /// Lowercases scheme and host, removes default ports (`80`/`443`),
    /// preserves non-default ports and reverse-proxy path prefixes,
    /// trims trailing slashes, strips query and fragment components,
    /// and rejects non-`http(s)` schemes, missing hosts, invalid ports,
    /// or embedded userinfo.
    public static func normalize(_ rawURLString: String) throws -> URL {
        let key = try canonicalKey(rawURLString)
        guard let url = URL(string: key) else {
            throw MumboServerURLNormalizationError.invalidURL
        }
        return url
    }

    /// Returns the canonical string key for `rawURLString`.
    public static func canonicalKey(_ rawURLString: String) throws -> String {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboServerURLNormalizationError.emptyURL
        }

        guard let components = URLComponents(string: trimmed) else {
            throw MumboServerURLNormalizationError.invalidURL
        }

        guard let rawScheme = components.scheme?.lowercased(),
              allowedSchemes.contains(rawScheme) else {
            throw MumboServerURLNormalizationError.unsupportedScheme
        }

        if hasEmbeddedUserInfo(components: components, rawURLString: trimmed) {
            throw MumboServerURLNormalizationError.embeddedUserInfo
        }

        guard let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            throw MumboServerURLNormalizationError.missingHost
        }

        let normalizedHost = formatHostForAuthority(rawHost.lowercased())

        let portPart: String
        if let port = components.port {
            guard (1...65535).contains(port) else {
                throw MumboServerURLNormalizationError.invalidPort
            }
            if (rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443) {
                portPart = ""
            } else {
                portPart = ":\(port)"
            }
        } else {
            portPart = ""
        }

        let normalizedPath = trimTrailingSlashes(components.percentEncodedPath)
        let key = "\(rawScheme)://\(normalizedHost)\(portPart)\(normalizedPath)"
        guard URL(string: key) != nil else {
            throw MumboServerURLNormalizationError.invalidURL
        }
        return key
    }

    /// Returns the canonical string key for an already-parsed `URL`.
    public static func canonicalKey(for url: URL) throws -> String {
        try canonicalKey(url.absoluteString)
    }

    /// Returns a canonical URL key (`scheme://host[:port][/path]`) for server-scoped
    /// local channel preferences (pin/hide), avoiding host-only collisions across
    /// distinct ports or reverse-proxy path prefixes.
    public static func channelPrefsServerKey(baseURLString: String) -> String {
        (try? canonicalKey(baseURLString)) ?? ""
    }

    /// Returns a validated canonical URL key (`scheme://host[:port][/path]`) for
    /// platform secure credential scoping (Keychain), never keying by host alone.
    public static func credentialScopeKey(baseURLString: String) throws -> String {
        try canonicalKey(baseURLString)
    }

    /// Builds a deterministic deduplication ID for recent-server records using
    /// the trimmed identity and canonicalized control-plane URL.
    /// Equivalent URLs (casing, trailing slashes, default ports) produce identical IDs.
    /// Embedded userinfo or malformed inputs are never echoed verbatim.
    public static func recentServerID(identity: String, baseURLString: String) -> String {
        let normalizedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let key = try canonicalKey(baseURLString)
            return "\(normalizedIdentity)@\(key)"
        } catch MumboServerURLNormalizationError.embeddedUserInfo {
            return "\(normalizedIdentity)@<invalid-userinfo>"
        } catch {
            return "\(normalizedIdentity)@<invalid-url>"
        }
    }

    fileprivate static func hasEmbeddedUserInfo(components: URLComponents, rawURLString: String) -> Bool {
        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil {
            return true
        }
        // Guard against empty userinfo such as "https://@example.com" on Foundation versions
        // where URLComponents leaves user/password nil while retaining "@" in the authority.
        if let schemeRange = rawURLString.range(of: "://") {
            let afterScheme = rawURLString[schemeRange.upperBound...]
            let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
                ?? afterScheme.endIndex
            let authority = afterScheme[..<authorityEnd]
            if authority.contains("@") {
                return true
            }
        }
        return false
    }

    private static func formatHostForAuthority(_ host: String) -> String {
        if host.contains(":") && !host.hasPrefix("[") && !host.hasSuffix("]") {
            return "[\(host)]"
        }
        return host
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var result = path
        while result.hasSuffix("/") {
            result.removeLast()
        }
        if result.isEmpty {
            return ""
        }
        return result.hasPrefix("/") ? result : "/\(result)"
    }
}

// MARK: - Deep Link Parsing & Routing

/// Redacted validation errors thrown when parsing untrusted or malformed `mumbo://` deep links.
/// Error descriptions never echo rejected secret values, raw URLs, or embedded userinfo.
public enum MumboDeepLinkError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case unsupportedScheme
    case missingServerURL
    case invalidServerURL(MumboServerURLNormalizationError)
    case embeddedUserInfo
    case forbiddenCredentialParameter(name: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Deep link URL is malformed"
        case .unsupportedScheme:
            return "Deep link must use the mumbo:// scheme or an https://.../join URL"
        case .missingServerURL:
            return "Deep link is missing a target server URL"
        case let .invalidServerURL(reason):
            return "Deep link target server URL is invalid: \(reason.errorDescription ?? "invalid URL")"
        case .embeddedUserInfo:
            return "Deep link must not contain embedded URL userinfo or credentials"
        case let .forbiddenCredentialParameter(name):
            return "Deep link must not contain credential parameter '\(name)'"
        }
    }
}

/// Parsed, validated dual-track deep link (`mumbo://join?...` or `https://<host>/join?...`)
/// containing only non-sensitive target metadata.
public struct MumboDeepLink: Equatable, Sendable {
    public static let scheme = "mumbo"
    public static let joinPathSuffix = "/join"

    /// Case-insensitive query/fragment parameter names that are strictly rejected.
    public static let forbiddenQueryParameters: Set<String> = [
        "password",
        "token",
        "jwt",
        "secret",
        "api_key",
        "api_secret",
        "access_token",
        "refresh_token",
        "id_token",
        "client_secret"
    ]

    private static let actionHosts: Set<String> = ["connect", "open", "join"]
    private static let universalSchemes: Set<String> = ["http", "https"]

    public let serverURL: URL
    public let canonicalServerURL: String
    public let channelID: String?
    public let channelPath: String?
    public let invite: String?
    public let displayName: String?

    public init(
        serverURL: URL,
        canonicalServerURL: String,
        channelID: String? = nil,
        channelPath: String? = nil,
        invite: String? = nil,
        displayName: String? = nil
    ) {
        self.serverURL = serverURL
        self.canonicalServerURL = canonicalServerURL
        self.channelID = channelID
        self.channelPath = channelPath
        self.invite = invite
        self.displayName = displayName
    }

    /// Parses and validates a raw `mumbo://...` or `https://<host>/join?...` URL string.
    /// Accepts canonical `channel` and backward-compatible alias `channel_id`, plus optional `invite`.
    public static func parse(_ rawURLString: String) throws -> MumboDeepLink {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !containsControlCharacters(trimmed),
              let components = URLComponents(string: trimmed) else {
            throw MumboDeepLinkError.invalidURL
        }

        guard let rawScheme = components.scheme?.lowercased(),
              rawScheme == Self.scheme || universalSchemes.contains(rawScheme) else {
            throw MumboDeepLinkError.unsupportedScheme
        }

        if MumboServerURLNormalizer.hasEmbeddedUserInfo(components: components, rawURLString: trimmed) {
            throw MumboDeepLinkError.embeddedUserInfo
        }

        try rejectForbiddenQueryItems(components.queryItems)
        try rejectForbiddenDelimitedParameters(components.percentEncodedQuery)
        try rejectForbiddenFragmentParameters(components.percentEncodedFragment)

        let queryMap = firstValueByLowercasedName(components.queryItems)
        let explicitServer = nonEmptyTrimmed(queryMap["server"])
        let rawServerCandidate: String

        if let serverParam = explicitServer {
            if let serverComponents = URLComponents(string: serverParam) {
                if MumboServerURLNormalizer.hasEmbeddedUserInfo(components: serverComponents, rawURLString: serverParam) {
                    throw MumboDeepLinkError.embeddedUserInfo
                }
                try rejectForbiddenQueryItems(serverComponents.queryItems)
                try rejectForbiddenDelimitedParameters(serverComponents.percentEncodedQuery)
                try rejectForbiddenFragmentParameters(serverComponents.percentEncodedFragment)
            }
            rawServerCandidate = serverParam
        } else if rawScheme == Self.scheme {
            rawServerCandidate = try buildServerURLFromHostAndPath(components)
        } else {
            rawServerCandidate = try buildServerURLFromUniversalJoinLink(components, scheme: rawScheme)
        }

        let canonicalURLString: String
        let normalizedURL: URL
        do {
            canonicalURLString = try MumboServerURLNormalizer.canonicalKey(rawServerCandidate)
            normalizedURL = try MumboServerURLNormalizer.normalize(canonicalURLString)
        } catch let error as MumboServerURLNormalizationError {
            if error == .embeddedUserInfo {
                throw MumboDeepLinkError.embeddedUserInfo
            }
            throw MumboDeepLinkError.invalidServerURL(error)
        }

        let resolvedChannelID = nonEmptyTrimmed(queryMap["channel"])
            ?? nonEmptyTrimmed(queryMap["channel_id"])
        let resolvedDisplayName = nonEmptyTrimmed(queryMap["display_name"])
            ?? nonEmptyTrimmed(queryMap["name"])

        return MumboDeepLink(
            serverURL: normalizedURL,
            canonicalServerURL: canonicalURLString,
            channelID: resolvedChannelID,
            channelPath: nonEmptyTrimmed(queryMap["channel_path"]),
            invite: nonEmptyTrimmed(queryMap["invite"]),
            displayName: resolvedDisplayName
        )
    }

    /// Parses and validates a `URL` value using `parse(_:)`.
    public static func parse(_ url: URL) throws -> MumboDeepLink {
        try parse(url.absoluteString)
    }

    /// Builds a canonical `mumbo://join?server=<url>[&channel=<id>][&invite=<code>]` deep link.
    /// Never embeds userinfo, passwords, tokens, or JWTs.
    public static func makeJoinURL(
        serverURL: String,
        channelID: String? = nil,
        invite: String? = nil
    ) throws -> URL {
        let canonical = try MumboServerURLNormalizer.canonicalKey(serverURL)
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "join"
        var items: [URLQueryItem] = [URLQueryItem(name: "server", value: canonical)]
        if let channel = nonEmptyTrimmed(channelID) {
            items.append(URLQueryItem(name: "channel", value: channel))
        }
        if let inviteCode = nonEmptyTrimmed(invite) {
            items.append(URLQueryItem(name: "invite", value: inviteCode))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw MumboDeepLinkError.invalidURL
        }
        return url
    }

    /// Builds a canonical `https://<host>[:<port>][/<prefix>]/join[?channel=<id>&invite=<code>]` Universal Link.
    /// Never embeds userinfo, passwords, tokens, or JWTs.
    public static func makeUniversalJoinURL(
        serverURL: String,
        channelID: String? = nil,
        invite: String? = nil
    ) throws -> URL {
        let canonical = try MumboServerURLNormalizer.canonicalKey(serverURL)
        guard var components = URLComponents(string: canonical) else {
            throw MumboDeepLinkError.invalidURL
        }
        let basePath = components.percentEncodedPath
        components.percentEncodedPath = basePath == "/" || basePath.isEmpty
            ? Self.joinPathSuffix
            : "\(basePath)\(Self.joinPathSuffix)"
        var items: [URLQueryItem] = []
        if let channel = nonEmptyTrimmed(channelID) {
            items.append(URLQueryItem(name: "channel", value: channel))
        }
        if let inviteCode = nonEmptyTrimmed(invite) {
            items.append(URLQueryItem(name: "invite", value: inviteCode))
        }
        components.queryItems = items.isEmpty ? nil : items
        guard let url = components.url else {
            throw MumboDeepLinkError.invalidURL
        }
        return url
    }

    private static func buildServerURLFromHostAndPath(_ components: URLComponents) throws -> String {
        guard let host = nonEmptyTrimmed(components.host) else {
            throw MumboDeepLinkError.missingServerURL
        }
        let lowerHost = host.lowercased()
        let path = components.percentEncodedPath
        if actionHosts.contains(lowerHost),
           components.port == nil,
           path.isEmpty || path == "/" {
            throw MumboDeepLinkError.missingServerURL
        }
        let formattedHost = lowerHost.contains(":") && !lowerHost.hasPrefix("[")
            ? "[\(lowerHost)]"
            : lowerHost
        let portPart = components.port.map { ":\($0)" } ?? ""
        return "https://\(formattedHost)\(portPart)\(path)"
    }

    private static func buildServerURLFromUniversalJoinLink(
        _ components: URLComponents,
        scheme: String
    ) throws -> String {
        var trimmedPath = components.percentEncodedPath
        while trimmedPath.hasSuffix("/") {
            trimmedPath.removeLast()
        }
        guard trimmedPath.lowercased().hasSuffix(Self.joinPathSuffix) else {
            throw MumboDeepLinkError.unsupportedScheme
        }
        let prefixRange = trimmedPath.index(trimmedPath.endIndex, offsetBy: -Self.joinPathSuffix.count)
        let prefixPath = String(trimmedPath[..<prefixRange])
        guard let host = nonEmptyTrimmed(components.host) else {
            throw MumboDeepLinkError.missingServerURL
        }
        let lowerHost = host.lowercased()
        let formattedHost = lowerHost.contains(":") && !lowerHost.hasPrefix("[")
            ? "[\(lowerHost)]"
            : lowerHost
        let portPart = components.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(formattedHost)\(portPart)\(prefixPath)"
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value <= 0x1F || scalar.value == 0x7F
        }
    }

    private static func rejectForbiddenQueryItems(_ items: [URLQueryItem]?) throws {
        guard let items else { return }
        for item in items {
            let lowerName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if forbiddenQueryParameters.contains(lowerName) {
                throw MumboDeepLinkError.forbiddenCredentialParameter(name: lowerName)
            }
        }
    }

    private static func rejectForbiddenDelimitedParameters(_ raw: String?) throws {
        guard let raw, !raw.isEmpty else { return }
        for part in raw.split(whereSeparator: { $0 == "?" || $0 == "&" || $0 == ";" }) {
            let rawKey = part.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
            guard !rawKey.isEmpty else { continue }
            let plusNormalized = rawKey.replacingOccurrences(of: "+", with: " ")
            let decoded = plusNormalized.removingPercentEncoding ?? plusNormalized
            let key = decoded.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if forbiddenQueryParameters.contains(key) {
                throw MumboDeepLinkError.forbiddenCredentialParameter(name: key)
            }
        }
    }

    private static func rejectForbiddenFragmentParameters(_ percentEncodedFragment: String?) throws {
        guard let fragment = percentEncodedFragment, !fragment.isEmpty else { return }
        try rejectForbiddenDelimitedParameters(fragment)
        let decoded = fragment.removingPercentEncoding ?? fragment
        try rejectForbiddenDelimitedParameters(decoded)
    }

    private static func firstValueByLowercasedName(_ items: [URLQueryItem]?) -> [String: String] {
        guard let items else { return [:] }
        var map: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            if map[key] == nil, let value = item.value {
                map[key] = value
            }
        }
        return map
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Pure routing decision for a parsed `MumboDeepLink` relative to the active server.
public enum MumboDeepLinkAction: Equatable, Sendable {
    case connectToServer(MumboDeepLink)
    case switchChannel(channelID: String?, channelPath: String?)
    case confirmServerSwitch(currentServerURL: String, target: MumboDeepLink)

    /// Determines whether handling `deepLink` should connect immediately, switch channels
    /// on the currently active server, or prompt for confirmation before switching servers.
    public static func resolveAction(
        for deepLink: MumboDeepLink,
        activeServerURL: String?
    ) -> MumboDeepLinkAction {
        guard let activeServerURL,
              !activeServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let normalizedActive = try? MumboServerURLNormalizer.canonicalKey(activeServerURL) else {
            return .connectToServer(deepLink)
        }

        if normalizedActive == deepLink.canonicalServerURL {
            return .switchChannel(channelID: deepLink.channelID, channelPath: deepLink.channelPath)
        }

        return .confirmServerSwitch(currentServerURL: normalizedActive, target: deepLink)
    }
}

// MARK: - Latency Classification & Bookmark Ordering

/// Shared RTT latency classification tier.
public enum MumboLatencyTier: String, Codable, CaseIterable, Equatable, Sendable {
    case good
    case fair
    case poor
    case unreachable

    /// Classifies an RTT measurement in milliseconds:
    /// - `0...125` -> `.good`
    /// - `126...250` -> `.fair`
    /// - `> 250` -> `.poor`
    /// - `nil` or negative -> `.unreachable`
    public static func classify(latencyMs: Int?) -> MumboLatencyTier {
        guard let latencyMs, latencyMs >= 0 else {
            return .unreachable
        }
        if latencyMs <= 125 {
            return .good
        }
        if latencyMs <= 250 {
            return .fair
        }
        return .poor
    }
}

/// Deterministic localized case-insensitive ordering helper for server bookmarks.
public enum MumboBookmarkOrdering {
    /// Sorts bookmarks by localized case-insensitive `name`, breaking ties by
    /// canonicalized server URL key and then `id.uuidString`.
    public static func sorted(_ bookmarks: [MumboServerBookmark]) -> [MumboServerBookmark] {
        bookmarks.sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }

            let lhsKey = bookmarkURLKey(lhs.baseURLString)
            let rhsKey = bookmarkURLKey(rhs.baseURLString)
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }

            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func bookmarkURLKey(_ rawURLString: String) -> String {
        if let key = try? MumboServerURLNormalizer.canonicalKey(rawURLString) {
            return key
        }
        return rawURLString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - Generation-Guarded Ping Tracker

/// Generation-guarded ping state tracker keyed by bookmark `UUID`.
/// Prevents stale completions from canceled, edited, or deleted bookmarks from overwriting UI state.
public struct MumboServerPingTracker: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        var activeGeneration: UInt64?
        var activeURLKey: String?
        var latestLatencyMs: Int?
        var failed: Bool
    }

    private var nextGeneration: UInt64 = 0
    private var entries: [UUID: Entry] = [:]

    public init() {}

    /// Starts a new ping request for `id` and `urlKey`, invalidating any earlier in-flight generation.
    /// If `urlKey` changed since the last ping for `id`, previous latency/failure state is cleared.
    @discardableResult
    public mutating func beginPing(for id: UUID, urlKey: String) -> UInt64 {
        let normalizedKey = Self.normalizeURLKey(urlKey)
        nextGeneration &+= 1
        if nextGeneration == 0 {
            nextGeneration = 1
        }
        let generation = nextGeneration

        if var existing = entries[id] {
            if existing.activeURLKey != normalizedKey {
                existing.latestLatencyMs = nil
                existing.failed = false
            }
            existing.activeGeneration = generation
            existing.activeURLKey = normalizedKey
            entries[id] = existing
        } else {
            entries[id] = Entry(
                activeGeneration: generation,
                activeURLKey: normalizedKey,
                latestLatencyMs: nil,
                failed: false
            )
        }

        return generation
    }

    /// Records a successful ping completion if `generation` (and optional `urlKey`) still match.
    /// Returns `true` when accepted, `false` when discarded as stale.
    /// Negative latencies are stored as unreachable/failed state.
    @discardableResult
    public mutating func completePing(
        id: UUID,
        generation: UInt64,
        latencyMs: Int,
        urlKey: String? = nil
    ) -> Bool {
        guard var entry = entries[id],
              entry.activeGeneration == generation else {
            return false
        }
        if let urlKey, entry.activeURLKey != Self.normalizeURLKey(urlKey) {
            return false
        }

        entry.activeGeneration = nil
        if latencyMs >= 0 {
            entry.latestLatencyMs = latencyMs
            entry.failed = false
        } else {
            entry.latestLatencyMs = nil
            entry.failed = true
        }
        entries[id] = entry
        return true
    }

    /// Records a ping failure if `generation` (and optional `urlKey`) still match.
    /// Returns `true` when accepted, `false` when discarded as stale.
    @discardableResult
    public mutating func failPing(
        id: UUID,
        generation: UInt64,
        urlKey: String? = nil
    ) -> Bool {
        guard var entry = entries[id],
              entry.activeGeneration == generation else {
            return false
        }
        if let urlKey, entry.activeURLKey != Self.normalizeURLKey(urlKey) {
            return false
        }

        entry.activeGeneration = nil
        entry.latestLatencyMs = nil
        entry.failed = true
        entries[id] = entry
        return true
    }

    /// Cancels any in-flight ping and removes stored ping state for `id`.
    public mutating func cancel(id: UUID) {
        entries.removeValue(forKey: id)
    }

    /// Cancels all in-flight pings and clears all tracked state.
    public mutating func cancelAll() {
        entries.removeAll()
    }

    /// Returns the latest recorded RTT in milliseconds for `id`, or `nil` if unavailable or failed.
    public func latencyMs(for id: UUID) -> Int? {
        guard let entry = entries[id], !entry.failed else {
            return nil
        }
        return entry.latestLatencyMs
    }

    /// Returns whether the latest completed ping attempt for `id` failed.
    public func isFailed(for id: UUID) -> Bool {
        entries[id]?.failed ?? false
    }

    /// Returns the latency tier for the latest state of `id`.
    public func latencyTier(for id: UUID) -> MumboLatencyTier {
        if isFailed(for: id) {
            return .unreachable
        }
        return MumboLatencyTier.classify(latencyMs: latencyMs(for: id))
    }

    /// Returns the currently active generation for `id`, if a ping is in flight.
    public func activeGeneration(for id: UUID) -> UInt64? {
        entries[id]?.activeGeneration
    }

    /// Snapshot of latest valid latencies keyed by bookmark `UUID`.
    public var latenciesByID: [UUID: Int] {
        var result: [UUID: Int] = [:]
        for (id, entry) in entries {
            if !entry.failed, let latency = entry.latestLatencyMs {
                result[id] = latency
            }
        }
        return result
    }

    /// Snapshot of bookmark `UUID`s whose latest ping failed.
    public var failedIDs: Set<UUID> {
        var result: Set<UUID> = []
        for (id, entry) in entries where entry.failed {
            result.insert(id)
        }
        return result
    }

    private static func normalizeURLKey(_ rawKey: String) -> String {
        if let canonical = try? MumboServerURLNormalizer.canonicalKey(rawKey) {
            return canonical
        }
        return rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - Widget Server Summary

/// Minimal non-sensitive server summary intended for future Widget extension sharing.
/// Explicitly excludes user identities, display names, tokens, and passwords.
public struct MumboWidgetServerSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let canonicalURL: String
    public let isPinned: Bool

    public init(
        id: UUID,
        name: String,
        canonicalURL: String,
        isPinned: Bool = false
    ) {
        self.id = id
        self.name = name
        self.canonicalURL = canonicalURL
        self.isPinned = isPinned
    }

    /// Builds a summary from a bookmark, canonicalizing its URL and stripping all identity fields.
    public init(bookmark: MumboServerBookmark, isPinned: Bool = false) throws {
        self.id = bookmark.id
        self.name = bookmark.name
        self.canonicalURL = try MumboServerURLNormalizer.canonicalKey(bookmark.baseURLString)
        self.isPinned = isPinned
    }
}
