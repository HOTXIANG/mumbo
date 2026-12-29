import Foundation
#if canImport(Security)
import Security
#endif

// MARK: - Canonical Credential Keys & Errors

/// Secret categories stored inside platform secure storage, scoped per canonical server URL.
public enum MumboCredentialKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case sessionRecord = "session_record"
    case refreshToken = "refresh_token"
    case accessToken = "access_token"
    case serverPassphrase = "server_passphrase"
    case accountPassword = "account_password"
}

/// Canonical, collision-free secure storage key scoped by `scheme://host[:port][/path]`
/// (never by host alone) and credential kind.
public struct MumboCredentialKey: Equatable, Hashable, Sendable {
    public let canonicalServerURL: String
    public let kind: MumboCredentialKind

    /// Validates and canonicalizes `serverURL` via `MumboServerURLNormalizer.canonicalKey`.
    public init(serverURL: String, kind: MumboCredentialKind) throws {
        do {
            self.canonicalServerURL = try MumboServerURLNormalizer.canonicalKey(serverURL)
        } catch let error as MumboServerURLNormalizationError {
            throw MumboCredentialStoreError.invalidServerURL(error)
        }
        self.kind = kind
    }

    /// Deterministic Keychain account identifier.
    /// Because `MumboServerURLNormalizer.canonicalKey` strips URL fragments (`#...`),
    /// `#` is guaranteed unambiguous as the separator between URL scope and kind.
    public var accountString: String {
        "\(canonicalServerURL)#\(kind.rawValue)"
    }
}

/// Redacted errors thrown by `MumboSecureCredentialStore` implementations.
/// Descriptions never echo secret bytes, refresh tokens, passphrases, or raw server URLs.
public enum MumboCredentialStoreError: Error, LocalizedError, Equatable, Sendable {
    /// Transient OS lock (Apple Keychain `errSecInteractionNotAllowed`, `-25308`).
    /// Callers MUST pause reconnect and retain cached identity rather than downgrading.
    case interactionNotAllowed
    case invalidServerURL(MumboServerURLNormalizationError)
    case encodingFailed
    case decodingFailed
    case storageFailed(status: Int32)

    public var isTransientLock: Bool {
        self == .interactionNotAllowed
    }

    public var errorDescription: String? {
        switch self {
        case .interactionNotAllowed:
            return "Secure credential storage is temporarily locked."
        case let .invalidServerURL(reason):
            return "Invalid server URL for credential storage: \(reason.errorDescription ?? "invalid URL")"
        case .encodingFailed:
            return "Failed to encode credential payload."
        case .decodingFailed:
            return "Failed to decode credential payload."
        case let .storageFailed(status):
            return "Secure credential storage operation failed (status \(status))."
        }
    }
}

// MARK: - Stored Session & Secret-Free Identity Summary

/// Sensitive session record persisted strictly inside platform secure storage (never in
/// `UserDefaults`, logs, MCP snapshots, or Handoff payloads).
public struct MumboStoredAuthSession: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let canonicalServerURL: String
    public let user: AuthUser
    public let refreshToken: String
    public let refreshExpiresAt: String
    public let accessToken: String?
    public let accessExpiresAt: String?
    public let familyID: String
    public let authMethod: String
    public let roles: [String]
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case canonicalServerURL = "canonical_server_url"
        case user
        case refreshToken = "refresh_token"
        case refreshExpiresAt = "refresh_expires_at"
        case accessToken = "access_token"
        case accessExpiresAt = "access_expires_at"
        case familyID = "family_id"
        case authMethod = "auth_method"
        case roles
        case updatedAt = "updated_at"
    }

    public init(
        canonicalServerURL: String,
        user: AuthUser,
        refreshToken: String,
        refreshExpiresAt: String,
        accessToken: String? = nil,
        accessExpiresAt: String? = nil,
        familyID: String,
        authMethod: String,
        roles: [String] = [],
        updatedAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.canonicalServerURL = canonicalServerURL
        self.user = user
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
        self.accessToken = accessToken
        self.accessExpiresAt = accessExpiresAt
        self.familyID = familyID
        self.authMethod = authMethod
        self.roles = roles
        self.updatedAt = updatedAt
    }

    public init(
        serverURL: String,
        response: AuthSessionResponse,
        roles: [String] = [],
        updatedAt: String = ISO8601DateFormatter().string(from: Date())
    ) throws {
        let canonical: String
        do {
            canonical = try MumboServerURLNormalizer.canonicalKey(serverURL)
        } catch let error as MumboServerURLNormalizationError {
            throw MumboCredentialStoreError.invalidServerURL(error)
        }
        self.init(
            canonicalServerURL: canonical,
            user: response.user,
            refreshToken: response.refreshToken,
            refreshExpiresAt: response.refreshExpiresAt,
            accessToken: response.accessToken,
            accessExpiresAt: response.accessExpiresAt,
            familyID: response.familyID,
            authMethod: response.authMethod,
            roles: roles,
            updatedAt: updatedAt
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        canonicalServerURL = try container.decode(String.self, forKey: .canonicalServerURL)
        user = try container.decode(AuthUser.self, forKey: .user)
        refreshToken = try container.decode(String.self, forKey: .refreshToken)
        refreshExpiresAt = try container.decode(String.self, forKey: .refreshExpiresAt)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken)
        accessExpiresAt = try container.decodeIfPresent(String.self, forKey: .accessExpiresAt)
        familyID = try container.decode(String.self, forKey: .familyID)
        authMethod = try container.decode(String.self, forKey: .authMethod)
        roles = try container.decodeIfPresent([String].self, forKey: .roles) ?? []
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
    }

    public var isGuest: Bool {
        user.provider == .guest
    }

    public var description: String {
        "MumboStoredAuthSession(server: \(canonicalServerURL), userID: \(user.userID), provider: \(user.provider.rawValue), refreshToken: <redacted>, accessToken: <redacted>)"
    }

    public var debugDescription: String {
        description
    }

    /// Returns a secret-free summary suitable for UI, logs, and MCP snapshots.
    public func redactedSummary(
        hasStoredCredentials: Bool = true,
        isCredentialStoreLocked: Bool = false
    ) -> MumboResolvedIdentitySummary {
        MumboResolvedIdentitySummary(
            canonicalServerURL: canonicalServerURL,
            userID: user.userID,
            displayName: user.displayName,
            username: user.username,
            provider: user.provider,
            authMethod: authMethod,
            roles: roles,
            isGuest: user.provider == .guest,
            hasStoredCredentials: hasStoredCredentials,
            isCredentialStoreLocked: isCredentialStoreLocked
        )
    }
}

/// Strictly secret-free resolved identity summary safe to expose in UI, logs, and MCP responses.
public struct MumboResolvedIdentitySummary: Codable, Equatable, Sendable {
    public let canonicalServerURL: String
    public let userID: String
    public let displayName: String
    public let username: String?
    public let provider: AuthIdentityProvider
    public let authMethod: String
    public let roles: [String]
    public let isGuest: Bool
    public let hasStoredCredentials: Bool
    public let isCredentialStoreLocked: Bool

    enum CodingKeys: String, CodingKey {
        case canonicalServerURL = "canonical_server_url"
        case userID = "user_id"
        case displayName = "display_name"
        case username
        case provider
        case authMethod = "auth_method"
        case roles
        case isGuest = "is_guest"
        case hasStoredCredentials = "has_stored_credentials"
        case isCredentialStoreLocked = "is_credential_store_locked"
    }

    public init(
        canonicalServerURL: String,
        userID: String,
        displayName: String,
        username: String? = nil,
        provider: AuthIdentityProvider,
        authMethod: String,
        roles: [String] = [],
        isGuest: Bool? = nil,
        hasStoredCredentials: Bool = false,
        isCredentialStoreLocked: Bool = false
    ) {
        self.canonicalServerURL = canonicalServerURL
        self.userID = userID
        self.displayName = displayName
        self.username = username
        self.provider = provider
        self.authMethod = authMethod
        self.roles = roles
        self.isGuest = isGuest ?? (provider == .guest)
        self.hasStoredCredentials = hasStoredCredentials
        self.isCredentialStoreLocked = isCredentialStoreLocked
    }

    /// Resolves a human-readable display label that never leaks a raw `usr_...` account ID
    /// when a display name or username is available, and falls back to `"Member"` for non-guest users.
    public static func resolveDisplayLabel(
        displayName: String?,
        username: String?,
        userID: String?,
        isGuest: Bool
    ) -> String {
        let trimmedDisplay = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedDisplay.isEmpty && !trimmedDisplay.hasPrefix("usr_") {
            return trimmedDisplay
        }
        if let cleanUsername = normalizedHandleComponent(username) {
            return cleanUsername
        }
        let trimmedID = userID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isGuest {
            return trimmedID.isEmpty ? "Guest" : trimmedID
        }
        return "Member"
    }

    /// Resolves a human-readable handle (without leading `@`), returning `nil` rather than exposing `usr_...`.
    public static func resolveHandle(
        username: String?,
        userID: String?
    ) -> String? {
        if let cleanUsername = normalizedHandleComponent(username) {
            return cleanUsername
        }
        let trimmedID = userID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedID.isEmpty || trimmedID.hasPrefix("usr_") {
            return nil
        }
        return trimmedID
    }

    private static func normalizedHandleComponent(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("@") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("usr_") else {
            return nil
        }
        return trimmed
    }

    public var preferredDisplayLabel: String {
        Self.resolveDisplayLabel(
            displayName: displayName,
            username: username,
            userID: userID,
            isGuest: isGuest
        )
    }

    public var preferredHandle: String? {
        Self.resolveHandle(username: username, userID: userID)
    }

    public var identityTypeLabel: String {
        isGuest ? "Guest" : "Registered"
    }

    public var providerLabel: String {
        switch provider {
        case .guest: return "Guest"
        case .passphrase: return "Passphrase"
        case .invite: return "Invite"
        case .local: return "Local Account"
        case .oidc: return "OIDC"
        case .passkey: return "Passkey"
        }
    }

    public func withCredentialStoreLocked(_ locked: Bool) -> MumboResolvedIdentitySummary {
        MumboResolvedIdentitySummary(
            canonicalServerURL: canonicalServerURL,
            userID: userID,
            displayName: displayName,
            username: username,
            provider: provider,
            authMethod: authMethod,
            roles: roles,
            isGuest: isGuest,
            hasStoredCredentials: hasStoredCredentials,
            isCredentialStoreLocked: locked
        )
    }

    /// Creates a secret-free guest identity summary when connecting without a stored auth session.
    public static func guestFallback(
        canonicalServerURL: String,
        identity: String,
        displayName: String,
        roles: [String] = [],
        isCredentialStoreLocked: Bool = false
    ) -> MumboResolvedIdentitySummary {
        MumboResolvedIdentitySummary(
            canonicalServerURL: canonicalServerURL,
            userID: identity,
            displayName: displayName.isEmpty ? identity : displayName,
            username: nil,
            provider: .guest,
            authMethod: "guest",
            roles: roles,
            isGuest: true,
            hasStoredCredentials: false,
            isCredentialStoreLocked: isCredentialStoreLocked
        )
    }

    public func redactedJSONValue() -> JSONValue {
        .object([
            "canonical_server_url": .string(canonicalServerURL),
            "user_id": .string(userID),
            "display_name": .string(displayName),
            "username": username.map(JSONValue.string) ?? .null,
            "provider": .string(provider.rawValue),
            "auth_method": .string(authMethod),
            "roles": .array(roles.map(JSONValue.string)),
            "is_guest": .bool(isGuest),
            "has_stored_credentials": .bool(hasStoredCredentials),
            "is_credential_store_locked": .bool(isCredentialStoreLocked)
        ])
    }
}

// MARK: - Secure Credential Store Protocol

/// Platform-abstracted secure credential storage interface.
/// All keys are scoped by canonical server URL (`scheme://host[:port][/path]`).
public protocol MumboSecureCredentialStore: Sendable {
    func saveSecret(_ value: Data, for key: MumboCredentialKey) throws
    func loadSecret(for key: MumboCredentialKey) throws -> Data?
    func deleteSecret(for key: MumboCredentialKey) throws
    func deleteAllSecrets(forServerURL serverURL: String) throws
    func containsSecret(for key: MumboCredentialKey) throws -> Bool
    func listStoredSessionServerURLs() throws -> [String]
}

public extension MumboSecureCredentialStore {
    func containsSecret(for key: MumboCredentialKey) throws -> Bool {
        try loadSecret(for: key) != nil
    }

    func listStoredSessionServerURLs() throws -> [String] {
        []
    }

    func saveString(_ value: String, for key: MumboCredentialKey) throws {
        guard let data = value.data(using: .utf8) else {
            throw MumboCredentialStoreError.encodingFailed
        }
        try saveSecret(data, for: key)
    }

    func loadString(for key: MumboCredentialKey) throws -> String? {
        guard let data = try loadSecret(for: key) else {
            return nil
        }
        guard let value = String(data: data, encoding: .utf8) else {
            throw MumboCredentialStoreError.decodingFailed
        }
        return value
    }

    func saveAuthSession(_ session: MumboStoredAuthSession) throws {
        let sessionKey = try MumboCredentialKey(serverURL: session.canonicalServerURL, kind: .sessionRecord)
        let refreshKey = try MumboCredentialKey(serverURL: session.canonicalServerURL, kind: .refreshToken)
        let accessKey = try MumboCredentialKey(serverURL: session.canonicalServerURL, kind: .accessToken)

        let canonicalSession = MumboStoredAuthSession(
            canonicalServerURL: sessionKey.canonicalServerURL,
            user: session.user,
            refreshToken: session.refreshToken,
            refreshExpiresAt: session.refreshExpiresAt,
            accessToken: session.accessToken,
            accessExpiresAt: session.accessExpiresAt,
            familyID: session.familyID,
            authMethod: session.authMethod,
            roles: session.roles,
            updatedAt: session.updatedAt
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload: Data
        do {
            payload = try encoder.encode(canonicalSession)
        } catch {
            throw MumboCredentialStoreError.encodingFailed
        }

        try saveSecret(payload, for: sessionKey)
        try saveString(canonicalSession.refreshToken, for: refreshKey)
        if let accessToken = canonicalSession.accessToken, !accessToken.isEmpty {
            try saveString(accessToken, for: accessKey)
        } else {
            try deleteSecret(for: accessKey)
        }
    }

    func loadAuthSession(forServerURL serverURL: String) throws -> MumboStoredAuthSession? {
        let sessionKey = try MumboCredentialKey(serverURL: serverURL, kind: .sessionRecord)
        guard let data = try loadSecret(for: sessionKey) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(MumboStoredAuthSession.self, from: data)
        } catch {
            throw MumboCredentialStoreError.decodingFailed
        }
    }

    func deleteAuthSession(forServerURL serverURL: String) throws {
        let sessionKey = try MumboCredentialKey(serverURL: serverURL, kind: .sessionRecord)
        let refreshKey = try MumboCredentialKey(serverURL: serverURL, kind: .refreshToken)
        let accessKey = try MumboCredentialKey(serverURL: serverURL, kind: .accessToken)
        try deleteSecret(for: sessionKey)
        try deleteSecret(for: refreshKey)
        try deleteSecret(for: accessKey)
    }

    func saveServerPassphrase(_ passphrase: String, forServerURL serverURL: String) throws {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .serverPassphrase)
        try saveString(passphrase, for: key)
    }

    func loadServerPassphrase(forServerURL serverURL: String) throws -> String? {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .serverPassphrase)
        return try loadString(for: key)
    }

    func deleteServerPassphrase(forServerURL serverURL: String) throws {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .serverPassphrase)
        try deleteSecret(for: key)
    }

    func saveAccountPassword(_ password: String, forServerURL serverURL: String) throws {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .accountPassword)
        try saveString(password, for: key)
    }

    func loadAccountPassword(forServerURL serverURL: String) throws -> String? {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .accountPassword)
        return try loadString(for: key)
    }

    func deleteAccountPassword(forServerURL serverURL: String) throws {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .accountPassword)
        try deleteSecret(for: key)
    }

    func hasAccountPassword(forServerURL serverURL: String) throws -> Bool {
        let key = try MumboCredentialKey(serverURL: serverURL, kind: .accountPassword)
        return try containsSecret(for: key)
    }

    /// Reads secret-free identity summaries for `knownServerURLs` (plus any indexed stored sessions)
    /// without prompting the user or exposing token/password bytes.
    func loadStoredIdentitySummaries(
        forServerURLs knownServerURLs: [String]
    ) -> (summaries: [MumboResolvedIdentitySummary], lockedServerURLs: Set<String>) {
        var orderedURLs: [String] = []
        var seen = Set<String>()

        func appendCanonical(_ raw: String) {
            guard let canonical = try? MumboServerURLNormalizer.canonicalKey(raw),
                  seen.insert(canonical).inserted else {
                return
            }
            orderedURLs.append(canonical)
        }

        for url in knownServerURLs {
            appendCanonical(url)
        }
        var locked = Set<String>()
        if let storedURLs = try? listStoredSessionServerURLs() {
            for url in storedURLs {
                appendCanonical(url)
            }
        }

        var summaries: [MumboResolvedIdentitySummary] = []
        for canonical in orderedURLs {
            do {
                if let session = try loadAuthSession(forServerURL: canonical) {
                    summaries.append(
                        session.redactedSummary(
                            hasStoredCredentials: true,
                            isCredentialStoreLocked: false
                        )
                    )
                }
            } catch let error as MumboCredentialStoreError where error.isTransientLock {
                locked.insert(canonical)
            } catch {
                // Skip unreadable/corrupt entries during passive startup hydration.
            }
        }
        return (summaries, locked)
    }
}

// MARK: - Apple Keychain Implementation (This-Device-Only, No iCloud Sync, No SecIdentity)

/// Apple Keychain-backed credential store using `kSecClassGenericPassword`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, and explicit
/// `kSecAttrSynchronizable = kCFBooleanFalse`.
public final class MumboKeychainCredentialStore: MumboSecureCredentialStore, @unchecked Sendable {
    public static let defaultService = "com.mumbo.credentials.v1"

    public let service: String
    private let lock = NSLock()

    public init(service: String = MumboKeychainCredentialStore.defaultService) {
        self.service = service
    }

    /// Builds the Keychain attribute dictionary for `saveSecret` (exposed internally for unit verification).
    func makeWriteAttributes(value: Data, for key: MumboCredentialKey) -> [String: Any] {
        #if canImport(Security)
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountString,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: value
        ]
        #else
        return [
            "service": service,
            "account": key.accountString,
            "accessible": "AfterFirstUnlockThisDeviceOnly",
            "synchronizable": false
        ]
        #endif
    }

    public func saveSecret(_ value: Data, for key: MumboCredentialKey) throws {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountString,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let attributes = makeWriteAttributes(value: value, for: key)

        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let updateAttributes: [String: Any] = [
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                kSecValueData as String: value
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus == errSecSuccess {
                return
            }
            throw Self.mapStatus(updateStatus)
        }
        throw Self.mapStatus(addStatus)
        #else
        throw MumboCredentialStoreError.storageFailed(status: -1)
        #endif
    }

    public func loadSecret(for key: MumboCredentialKey) throws -> Data? {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountString,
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
        guard let data = item as? Data else {
            throw MumboCredentialStoreError.decodingFailed
        }
        return data
        #else
        throw MumboCredentialStoreError.storageFailed(status: -1)
        #endif
    }

    public func deleteSecret(for key: MumboCredentialKey) throws {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountString,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw Self.mapStatus(status)
        #else
        throw MumboCredentialStoreError.storageFailed(status: -1)
        #endif
    }

    public func containsSecret(for key: MumboCredentialKey) throws -> Bool {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountString,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return false
        }
        if status == errSecSuccess {
            return true
        }
        throw Self.mapStatus(status)
        #else
        throw MumboCredentialStoreError.storageFailed(status: -1)
        #endif
    }

    public func listStoredSessionServerURLs() throws -> [String] {
        #if canImport(Security)
        lock.lock()
        defer { lock.unlock() }

        let suffix = "#\(MumboCredentialKind.sessionRecord.rawValue)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return []
        }
        if status != errSecSuccess {
            throw Self.mapStatus(status)
        }
        let rows: [[String: Any]]
        if let list = item as? [[String: Any]] {
            rows = list
        } else if let single = item as? [String: Any] {
            rows = [single]
        } else {
            return []
        }
        var urls = Set<String>()
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.hasSuffix(suffix) else {
                continue
            }
            let rawURL = String(account.dropLast(suffix.count))
            if let canonical = try? MumboServerURLNormalizer.canonicalKey(rawURL) {
                urls.insert(canonical)
            }
        }
        return urls.sorted()
        #else
        return []
        #endif
    }

    public func deleteAllSecrets(forServerURL serverURL: String) throws {
        for kind in MumboCredentialKind.allCases {
            let key = try MumboCredentialKey(serverURL: serverURL, kind: kind)
            try deleteSecret(for: key)
        }
    }

    #if canImport(Security)
    static func mapStatus(_ status: OSStatus) -> MumboCredentialStoreError {
        if status == errSecInteractionNotAllowed {
            return .interactionNotAllowed
        }
        return .storageFailed(status: status)
    }
    #endif
}

// MARK: - In-Memory Mock Store (Offline Unit Tests & Previews)

/// Thread-safe in-memory credential store supporting fault injection for offline unit tests.
public final class MumboInMemoryCredentialStore: MumboSecureCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var _simulatedReadError: MumboCredentialStoreError?
    private var _simulatedWriteError: MumboCredentialStoreError?
    private var _simulatedDeleteError: MumboCredentialStoreError?

    public init() {}

    public var simulatedReadError: MumboCredentialStoreError? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedReadError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedReadError = newValue
        }
    }

    public var simulatedWriteError: MumboCredentialStoreError? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedWriteError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedWriteError = newValue
        }
    }

    public var simulatedDeleteError: MumboCredentialStoreError? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedDeleteError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedDeleteError = newValue
        }
    }

    public var storedAccountStrings: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(storage.keys)
    }

    public func saveSecret(_ value: Data, for key: MumboCredentialKey) throws {
        lock.lock()
        defer { lock.unlock() }
        if let err = _simulatedWriteError {
            throw err
        }
        storage[key.accountString] = value
    }

    public func loadSecret(for key: MumboCredentialKey) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let err = _simulatedReadError {
            throw err
        }
        return storage[key.accountString]
    }

    public func deleteSecret(for key: MumboCredentialKey) throws {
        lock.lock()
        defer { lock.unlock() }
        if let err = _simulatedDeleteError {
            throw err
        }
        storage.removeValue(forKey: key.accountString)
    }

    public func deleteAllSecrets(forServerURL serverURL: String) throws {
        for kind in MumboCredentialKind.allCases {
            let key = try MumboCredentialKey(serverURL: serverURL, kind: kind)
            try deleteSecret(for: key)
        }
    }

    public func containsSecret(for key: MumboCredentialKey) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let err = _simulatedReadError {
            throw err
        }
        return storage[key.accountString] != nil
    }

    public func listStoredSessionServerURLs() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let err = _simulatedReadError {
            throw err
        }
        let suffix = "#\(MumboCredentialKind.sessionRecord.rawValue)"
        var urls = Set<String>()
        for account in storage.keys where account.hasSuffix(suffix) {
            let rawURL = String(account.dropLast(suffix.count))
            if let canonical = try? MumboServerURLNormalizer.canonicalKey(rawURL) {
                urls.insert(canonical)
            }
        }
        return urls.sorted()
    }

    public func hasSecret(for key: MumboCredentialKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[key.accountString] != nil
    }
}

// MARK: - Non-Downgrade Session-Scoped Identity Cache

/// Outcome of resolving credentials for a server during connect or background reconnect.
/// Transient Keychain locks (`errSecInteractionNotAllowed`) return `.deferredKeychainLocked`
/// and NEVER silently downgrade to an anonymous or different identity.
public enum MumboIdentityResolutionOutcome: Equatable, Sendable {
    case resolved(session: MumboStoredAuthSession, summary: MumboResolvedIdentitySummary)
    case deferredKeychainLocked(cachedIdentity: MumboResolvedIdentitySummary?)
    case preservedCachedIdentity(MumboResolvedIdentitySummary)
    case none
    case failed(MumboCredentialStoreError, cachedIdentity: MumboResolvedIdentitySummary?)
}

/// In-memory session-scoped cache of secret-free resolved identities keyed by canonical server URL.
/// Prevents background reconnects from silently downgrading to anonymous when Keychain is locked.
public struct MumboResolvedIdentityCache: Equatable, Sendable {
    private var entries: [String: MumboResolvedIdentitySummary] = [:]

    public init() {}

    @discardableResult
    public mutating func store(_ summary: MumboResolvedIdentitySummary) -> Bool {
        guard let key = try? MumboServerURLNormalizer.canonicalKey(summary.canonicalServerURL) else {
            return false
        }
        entries[key] = summary
        return true
    }

    public func summary(forServerURL serverURL: String) -> MumboResolvedIdentitySummary? {
        guard let key = try? MumboServerURLNormalizer.canonicalKey(serverURL) else {
            return nil
        }
        return entries[key]
    }

    public mutating func markCredentialStoreLocked(forServerURL serverURL: String, locked: Bool) {
        guard let key = try? MumboServerURLNormalizer.canonicalKey(serverURL),
              let existing = entries[key] else {
            return
        }
        entries[key] = existing.withCredentialStoreLocked(locked)
    }

    public mutating func remove(forServerURL serverURL: String) {
        guard let key = try? MumboServerURLNormalizer.canonicalKey(serverURL) else {
            return
        }
        entries.removeValue(forKey: key)
    }

    public mutating func clear() {
        entries.removeAll()
    }

    public var allSummaries: [MumboResolvedIdentitySummary] {
        entries.values.sorted { $0.canonicalServerURL < $1.canonicalServerURL }
    }

    /// Resolves credentials for `serverURL` from `store` without ever downgrading identity.
    /// - Returns `.resolved` and refreshes the cache when secure storage returns a session.
    /// - Returns `.deferredKeychainLocked` (preserving cached identity) on `errSecInteractionNotAllowed`.
    /// - Returns `.preservedCachedIdentity` if storage returned `nil` while a prior session identity is cached.
    /// - Returns `.failed` (preserving cached identity) on unexpected storage errors.
    public mutating func resolveForReconnect(
        serverURL: String,
        store: any MumboSecureCredentialStore
    ) -> MumboIdentityResolutionOutcome {
        let canonicalKey: String
        do {
            canonicalKey = try MumboServerURLNormalizer.canonicalKey(serverURL)
        } catch let error as MumboServerURLNormalizationError {
            return .failed(.invalidServerURL(error), cachedIdentity: nil)
        } catch {
            return .failed(.invalidServerURL(.invalidURL), cachedIdentity: nil)
        }

        let cached = entries[canonicalKey]
        do {
            if let session = try store.loadAuthSession(forServerURL: canonicalKey) {
                let summary = session.redactedSummary(
                    hasStoredCredentials: true,
                    isCredentialStoreLocked: false
                )
                entries[canonicalKey] = summary
                return .resolved(session: session, summary: summary)
            }
            if let cached, cached.hasStoredCredentials || !cached.isGuest {
                return .preservedCachedIdentity(cached)
            }
            return .none
        } catch let error as MumboCredentialStoreError where error.isTransientLock {
            if let cached {
                let lockedSummary = cached.withCredentialStoreLocked(true)
                entries[canonicalKey] = lockedSummary
                return .deferredKeychainLocked(cachedIdentity: lockedSummary)
            }
            return .deferredKeychainLocked(cachedIdentity: nil)
        } catch let error as MumboCredentialStoreError {
            return .failed(error, cachedIdentity: cached)
        } catch {
            return .failed(.storageFailed(status: -1), cachedIdentity: cached)
        }
    }
}
