import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Admin Auth & Roles

/// Operator role returned by `/api/v1/admin/auth/login` and `/api/v1/admin/auth/me`.
public enum MumboAdminRole: String, Codable, Hashable, Sendable, CaseIterable {
    case viewer
    case moderator
    case admin

    public var displayName: String {
        switch self {
        case .viewer: return "Viewer"
        case .moderator: return "Moderator"
        case .admin: return "Admin"
        }
    }

    public var canModerate: Bool {
        self == .moderator || self == .admin
    }

    public var canManageIPBans: Bool {
        self == .admin
    }

    public var canManageRegisteredUsers: Bool {
        self == .admin
    }

    public var canManageChannelACL: Bool {
        self == .admin
    }
}

public struct AdminLoginRequest: Codable, Equatable, Sendable {
    public let token: String

    public init(token: String) {
        self.token = token
    }
}

public struct AdminSessionResponse: Codable, Equatable, Sendable {
    public let subject: String
    public let role: MumboAdminRole
    public let authMethod: String
    public let csrfToken: String?
    public let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case subject
        case role
        case authMethod = "auth_method"
        case csrfToken = "csrf_token"
        case expiresAt = "expires_at"
    }

    public init(
        subject: String,
        role: MumboAdminRole,
        authMethod: String,
        csrfToken: String? = nil,
        expiresAt: String? = nil
    ) {
        self.subject = subject
        self.role = role
        self.authMethod = authMethod
        self.csrfToken = csrfToken
        self.expiresAt = expiresAt
    }
}

// MARK: - Participant Moderation

public enum AdminModerationAction: String, Codable, Equatable, Sendable {
    case kick
    case mute
    case deafen
    case move
}

public struct AdminKickRequest: Codable, Equatable, Sendable {
    public let reason: String?

    public init(reason: String? = nil) {
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }
}

public struct AdminMuteRequest: Codable, Equatable, Sendable {
    public let muted: Bool
    public let reason: String?

    public init(muted: Bool, reason: String? = nil) {
        self.muted = muted
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }
}

public struct AdminDeafenRequest: Codable, Equatable, Sendable {
    public let deafened: Bool
    public let reason: String?

    public init(deafened: Bool, reason: String? = nil) {
        self.deafened = deafened
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }
}

public struct AdminMoveRequest: Codable, Equatable, Sendable {
    public let targetChannelID: String
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case targetChannelID = "target_channel_id"
        case reason
    }

    public init(targetChannelID: String, reason: String? = nil) {
        self.targetChannelID = targetChannelID
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }
}

public struct MoveChannelParticipantRequest: Codable, Equatable, Sendable {
    public let targetChannelID: String
    public let reason: String?
    public let password: String?

    enum CodingKeys: String, CodingKey {
        case targetChannelID = "target_channel_id"
        case reason
        case password
    }

    public init(
        targetChannelID: String,
        reason: String? = nil,
        password: String? = nil
    ) {
        self.targetChannelID = targetChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        if let password, !password.isEmpty {
            self.password = password
        } else {
            self.password = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(targetChannelID, forKey: .targetChannelID)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encodeIfPresent(password, forKey: .password)
    }
}

public struct AdminModerationResponse: Codable, Equatable, Sendable {
    public let roomName: String
    public let identity: String
    public let action: AdminModerationAction
    public let reason: String?
    public let ok: Bool
    public let muted: Bool?
    public let deafened: Bool?
    public let wasMutedBeforeDeafen: Bool?
    public let canSubscribe: Bool?
    public let mutedTrackSIDs: [String]?
    public let targetChannelID: String?
    public let destinationRoom: String?
    public let moveMode: String?
    public let requestID: String?

    enum CodingKeys: String, CodingKey {
        case roomName = "room_name"
        case identity
        case action
        case reason
        case ok
        case muted
        case deafened
        case wasMutedBeforeDeafen = "was_muted_before_deafen"
        case canSubscribe = "can_subscribe"
        case mutedTrackSIDs = "muted_track_sids"
        case targetChannelID = "target_channel_id"
        case destinationRoom = "destination_room"
        case moveMode = "move_mode"
        case requestID = "request_id"
    }

    public init(
        roomName: String,
        identity: String,
        action: AdminModerationAction,
        reason: String? = nil,
        ok: Bool = true,
        muted: Bool? = nil,
        deafened: Bool? = nil,
        wasMutedBeforeDeafen: Bool? = nil,
        canSubscribe: Bool? = nil,
        mutedTrackSIDs: [String]? = nil,
        targetChannelID: String? = nil,
        destinationRoom: String? = nil,
        moveMode: String? = nil,
        requestID: String? = nil
    ) {
        self.roomName = roomName
        self.identity = identity
        self.action = action
        self.reason = reason
        self.ok = ok
        self.muted = muted
        self.deafened = deafened
        self.wasMutedBeforeDeafen = wasMutedBeforeDeafen
        self.canSubscribe = canSubscribe
        self.mutedTrackSIDs = mutedTrackSIDs
        self.targetChannelID = targetChannelID
        self.destinationRoom = destinationRoom
        self.moveMode = moveMode
        self.requestID = requestID
    }
}

// MARK: - User Bio Reset (Issue #318)

public struct AdminResetUserBioRequest: Codable, Equatable, Sendable {
    public let reason: String?

    public init(reason: String? = nil) {
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }
}

public struct AdminUserProfile: Codable, Equatable, Sendable {
    public let userID: String
    public let displayName: String?
    public let bio: String
    public let hasAvatar: Bool
    public let avatarETag: String?
    public let avatarMimeType: String?
    public let avatarSizeBytes: Int64?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
        case bio
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
        case avatarMimeType = "avatar_mime_type"
        case avatarSizeBytes = "avatar_size_bytes"
        case updatedAt = "updated_at"
    }

    public init(
        userID: String,
        displayName: String? = nil,
        bio: String = "",
        hasAvatar: Bool = false,
        avatarETag: String? = nil,
        avatarMimeType: String? = nil,
        avatarSizeBytes: Int64? = nil,
        updatedAt: String? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.bio = bio
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
        self.avatarMimeType = avatarMimeType
        self.avatarSizeBytes = avatarSizeBytes
        self.updatedAt = updatedAt
    }
}

public struct AdminResetUserBioResponse: Codable, Equatable, Sendable {
    public let userID: String
    public let hadBio: Bool
    public let profile: AdminUserProfile

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case hadBio = "had_bio"
        case profile
    }

    public init(userID: String, hadBio: Bool, profile: AdminUserProfile) {
        self.userID = userID
        self.hadBio = hadBio
        self.profile = profile
    }
}

// MARK: - Ban Management & Strict IPv4/IPv6 CIDR Validation

public struct AdminBan: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let identity: String?
    public let ipCIDR: String?
    public let reason: String
    public let expiresAt: String?
    public let version: Int64
    public let createdBy: String?
    public let createdAt: String
    public let updatedAt: String
    public let disconnectedCount: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case identity
        case ipCIDR = "ip_cidr"
        case reason
        case expiresAt = "expires_at"
        case version
        case createdBy = "created_by"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case disconnectedCount = "disconnected_count"
    }

    public init(
        id: String,
        identity: String? = nil,
        ipCIDR: String? = nil,
        reason: String,
        expiresAt: String? = nil,
        version: Int64,
        createdBy: String? = nil,
        createdAt: String,
        updatedAt: String,
        disconnectedCount: Int? = nil
    ) {
        self.id = id
        self.identity = identity
        self.ipCIDR = ipCIDR
        self.reason = reason
        self.expiresAt = expiresAt
        self.version = version
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.disconnectedCount = disconnectedCount
    }

    public var isPermanent: Bool {
        expiresAt == nil
    }

    public var isIPMasked: Bool {
        guard let ipCIDR else { return false }
        return MumboCIDRValidator.isMasked(ipCIDR)
    }
}

public struct AdminBanListResponse: Codable, Equatable, Sendable {
    public let bans: [AdminBan]

    public init(bans: [AdminBan]) {
        self.bans = bans
    }
}

public struct AdminCreateBanRequest: Codable, Equatable, Sendable {
    public let identity: String?
    public let ipCIDR: String?
    public let reason: String?
    public let expiresAt: String?
    public let disconnectActive: Bool?

    enum CodingKeys: String, CodingKey {
        case identity
        case ipCIDR = "ip_cidr"
        case reason
        case expiresAt = "expires_at"
        case disconnectActive = "disconnect_active"
    }

    public init(
        identity: String? = nil,
        ipCIDR: String? = nil,
        reason: String? = nil,
        expiresAt: String? = nil,
        disconnectActive: Bool? = nil
    ) {
        self.identity = identity?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.ipCIDR = ipCIDR?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.expiresAt = expiresAt?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.disconnectActive = disconnectActive
    }
}

/// Patch payload for `PATCH /api/v1/admin/bans/{id}`.
/// Supports explicit `expires_at: null` encoding when clearing expiry to make a ban permanent.
public struct AdminUpdateBanRequest: Equatable, Sendable, Encodable {
    public enum ExpiryPatch: Equatable, Sendable {
        case unchanged
        case set(String)
        case clearPermanent
    }

    public let identity: String?
    public let ipCIDR: String?
    public let reason: String?
    public let expiry: ExpiryPatch
    public let version: Int64?

    enum CodingKeys: String, CodingKey {
        case identity
        case ipCIDR = "ip_cidr"
        case reason
        case expiresAt = "expires_at"
        case version
    }

    public init(
        identity: String? = nil,
        ipCIDR: String? = nil,
        reason: String? = nil,
        expiry: ExpiryPatch = .unchanged,
        version: Int64? = nil
    ) {
        self.identity = identity
        self.ipCIDR = ipCIDR
        self.reason = reason
        self.expiry = expiry
        self.version = version
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let identity {
            try container.encode(identity, forKey: .identity)
        }
        if let ipCIDR {
            try container.encode(ipCIDR, forKey: .ipCIDR)
        }
        if let reason {
            try container.encode(reason, forKey: .reason)
        }
        switch expiry {
        case .unchanged:
            break
        case let .set(iso8601):
            try container.encode(iso8601, forKey: .expiresAt)
        case .clearPermanent:
            try container.encodeNil(forKey: .expiresAt)
        }
        if let version {
            try container.encode(version, forKey: .version)
        }
    }
}

public enum MumboBanDurationPreset: String, CaseIterable, Identifiable, Sendable {
    case fifteenMinutes = "15m"
    case oneHour = "1h"
    case oneDay = "24h"
    case sevenDays = "7d"
    case permanent = "permanent"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fifteenMinutes: return "15 minutes"
        case .oneHour: return "1 hour"
        case .oneDay: return "24 hours"
        case .sevenDays: return "7 days"
        case .permanent: return "Permanent"
        }
    }

    public func expiresAtISO8601(from now: Date = Date()) -> String? {
        let interval: TimeInterval
        switch self {
        case .fifteenMinutes: interval = 15 * 60
        case .oneHour: interval = 60 * 60
        case .oneDay: interval = 24 * 60 * 60
        case .sevenDays: interval = 7 * 24 * 60 * 60
        case .permanent: return nil
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: now.addingTimeInterval(interval))
    }
}

public enum MumboCIDRFamily: String, Equatable, Sendable {
    case ipv4
    case ipv6
}

public struct MumboValidatedCIDR: Equatable, Sendable {
    public let family: MumboCIDRFamily
    public let canonicalCIDR: String
    public let prefixLength: Int

    public init(family: MumboCIDRFamily, canonicalCIDR: String, prefixLength: Int) {
        self.family = family
        self.canonicalCIDR = canonicalCIDR
        self.prefixLength = prefixLength
    }
}

public enum MumboCIDRValidationError: Error, Equatable, LocalizedError, Sendable {
    case empty
    case zoneIdentifierNotAllowed
    case malformedAddress(String)
    case invalidPrefixLength(String)
    case wildcardPrefixNotAllowed
    case ipv4MappedPrefixTooShort(Int)

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "IP address or CIDR prefix cannot be empty."
        case .zoneIdentifierNotAllowed:
            return "IPv6 zone identifiers (e.g. %en0) are not allowed."
        case let .malformedAddress(value):
            return "Invalid IPv4 or IPv6 address: \"\(value)\"."
        case let .invalidPrefixLength(value):
            return "Invalid CIDR prefix length: \"\(value)\"."
        case .wildcardPrefixNotAllowed:
            return "Wildcard /0 prefixes are not allowed."
        case let .ipv4MappedPrefixTooShort(bits):
            return "IPv4-mapped IPv6 prefix length /\(bits) must be at least /96."
        }
    }
}

/// Strict IPv4 and IPv6 CIDR validator matching the server's `net/netip` rules.
/// Rejects malformed addresses, zone IDs, wildcard `/0`, and short IPv4-mapped IPv6
/// prefixes (`< 96`), and NEVER collapses malformed inputs to `0.0.0.0` or `::`.
public enum MumboCIDRValidator {
    /// Returns true if the server returned a masked CIDR string (e.g. `192.0.*.*/24`, `2001:db8::*/32`, `***`).
    public static func isMasked(_ raw: String) -> Bool {
        raw.contains("*")
    }

    public static func validate(_ raw: String) -> Result<MumboValidatedCIDR, MumboCIDRValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.empty)
        }
        if trimmed.contains("%") {
            return .failure(.zoneIdentifierNotAllowed)
        }
        if trimmed.contains(where: { $0.isWhitespace }) {
            return .failure(.malformedAddress(trimmed))
        }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            return .failure(.malformedAddress(trimmed))
        }

        let addressString = String(parts[0])
        guard !addressString.isEmpty else {
            return .failure(.malformedAddress(trimmed))
        }

        let explicitPrefix: Int?
        if parts.count == 2 {
            let prefixString = String(parts[1])
            guard !prefixString.isEmpty,
                  prefixString.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(prefixString.count > 1 && prefixString.hasPrefix("0")),
                  let parsed = Int(prefixString) else {
                return .failure(.invalidPrefixLength(prefixString))
            }
            explicitPrefix = parsed
        } else {
            explicitPrefix = nil
        }

        if addressString.contains(":") {
            return validateIPv6(addressString: addressString, explicitPrefix: explicitPrefix)
        } else {
            return validateIPv4(addressString: addressString, explicitPrefix: explicitPrefix)
        }
    }

    private static func validateIPv4(
        addressString: String,
        explicitPrefix: Int?
    ) -> Result<MumboValidatedCIDR, MumboCIDRValidationError> {
        // Strict dotted-quad check: exactly 4 decimal octets, no leading zeros (e.g. "010"), no hex/shorthand.
        let octets = addressString.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else {
            return .failure(.malformedAddress(addressString))
        }
        for octet in octets {
            guard !octet.isEmpty,
                  octet.count <= 3,
                  octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(octet.count > 1 && octet.hasPrefix("0")),
                  let value = Int(octet),
                  (0...255).contains(value) else {
                return .failure(.malformedAddress(addressString))
            }
        }

        var addr = in_addr()
        let ok = addressString.withCString { cstr in
            inet_pton(AF_INET, cstr, &addr)
        }
        guard ok == 1 else {
            return .failure(.malformedAddress(addressString))
        }

        let bits = explicitPrefix ?? 32
        if bits == 0 {
            return .failure(.wildcardPrefixNotAllowed)
        }
        guard (1...32).contains(bits) else {
            return .failure(.invalidPrefixLength("\(bits)"))
        }

        var bytes = withUnsafeBytes(of: &addr) { Array($0) }
        maskBytes(&bytes, prefixBits: bits)
        var maskedAddr = in_addr()
        withUnsafeMutableBytes(of: &maskedAddr) { dest in
            dest.copyBytes(from: bytes)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &maskedAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return .failure(.malformedAddress(addressString))
        }
        let canonicalAddress = String(cString: buffer)
        return .success(
            MumboValidatedCIDR(
                family: .ipv4,
                canonicalCIDR: "\(canonicalAddress)/\(bits)",
                prefixLength: bits
            )
        )
    }

    private static func validateIPv6(
        addressString: String,
        explicitPrefix: Int?
    ) -> Result<MumboValidatedCIDR, MumboCIDRValidationError> {
        // Reject brackets or stray characters before passing to inet_pton.
        if addressString.contains("[") || addressString.contains("]") {
            return .failure(.malformedAddress(addressString))
        }

        var addr6 = in6_addr()
        let ok = addressString.withCString { cstr in
            inet_pton(AF_INET6, cstr, &addr6)
        }
        guard ok == 1 else {
            return .failure(.malformedAddress(addressString))
        }

        let bits = explicitPrefix ?? 128
        if bits == 0 {
            return .failure(.wildcardPrefixNotAllowed)
        }
        guard (1...128).contains(bits) else {
            return .failure(.invalidPrefixLength("\(bits)"))
        }

        var bytes = withUnsafeBytes(of: &addr6) { Array($0) }

        // Check IPv4-mapped IPv6 (::ffff:0:0/96): first 10 bytes == 0, bytes 10..11 == 0xff.
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
        if isIPv4Mapped {
            if bits < 96 {
                return .failure(.ipv4MappedPrefixTooShort(bits))
            }
            let v4Bits = bits - 96
            if v4Bits == 0 {
                return .failure(.wildcardPrefixNotAllowed)
            }
            var v4Bytes = Array(bytes[12..<16])
            maskBytes(&v4Bytes, prefixBits: v4Bits)
            var v4Addr = in_addr()
            withUnsafeMutableBytes(of: &v4Addr) { dest in
                dest.copyBytes(from: v4Bytes)
            }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &v4Addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return .failure(.malformedAddress(addressString))
            }
            let canonicalV4 = String(cString: buffer)
            return .success(
                MumboValidatedCIDR(
                    family: .ipv4,
                    canonicalCIDR: "\(canonicalV4)/\(v4Bits)",
                    prefixLength: v4Bits
                )
            )
        }

        maskBytes(&bytes, prefixBits: bits)
        var maskedAddr6 = in6_addr()
        withUnsafeMutableBytes(of: &maskedAddr6) { dest in
            dest.copyBytes(from: bytes)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &maskedAddr6, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return .failure(.malformedAddress(addressString))
        }
        let canonicalAddress = String(cString: buffer)
        return .success(
            MumboValidatedCIDR(
                family: .ipv6,
                canonicalCIDR: "\(canonicalAddress)/\(bits)",
                prefixLength: bits
            )
        )
    }

    private static func maskBytes(_ bytes: inout [UInt8], prefixBits: Int) {
        let fullBytes = prefixBits / 8
        let remainingBits = prefixBits % 8
        if fullBytes < bytes.count {
            if remainingBits > 0 {
                let mask: UInt8 = 0xFF << (8 - remainingBits)
                bytes[fullBytes] &= mask
                if fullBytes + 1 < bytes.count {
                    for idx in (fullBytes + 1)..<bytes.count {
                        bytes[idx] = 0
                    }
                }
            } else {
                for idx in fullBytes..<bytes.count {
                    bytes[idx] = 0
                }
            }
        }
    }
}

// MARK: - RBAC Roles & Channel Role/ACL Overrides (PR #355)

public enum ACLPermission: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case traverse
    case enter
    case speak
    case textMessage = "text_message"
    case screenShare = "screen_share"
    case screenShareAudio = "screen_share_audio"
    case camera
    case writeACL = "write_acl"
    case move
    case manageMessages = "manage_messages"
    case createInvite = "create_invite"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .traverse: return "Traverse"
        case .enter: return "Enter Channel"
        case .speak: return "Speak"
        case .textMessage: return "Send Messages"
        case .screenShare: return "Screen Share"
        case .screenShareAudio: return "Share System Audio"
        case .camera: return "Camera Video"
        case .writeACL: return "Manage ACL"
        case .move: return "Move Participants"
        case .manageMessages: return "Manage Messages"
        case .createInvite: return "Create Invites"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .traverse: return "arrow.turn.down.right"
        case .enter: return "door.left.hand.open"
        case .speak: return "mic.fill"
        case .textMessage: return "text.bubble.fill"
        case .screenShare: return "rectangle.on.rectangle"
        case .screenShareAudio: return "speaker.wave.2.fill"
        case .camera: return "video.fill"
        case .writeACL: return "lock.shield.fill"
        case .move: return "arrow.right.arrow.left"
        case .manageMessages: return "trash.fill"
        case .createInvite: return "person.badge.plus"
        }
    }
}

public struct ACLSyncError: Codable, Equatable, Sendable {
    public let channelID: String
    public let roomName: String
    public let identity: String?
    public let action: String
    public let error: String

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case roomName = "room_name"
        case identity
        case action
        case error
    }

    public init(
        channelID: String,
        roomName: String,
        identity: String? = nil,
        action: String,
        error: String
    ) {
        self.channelID = channelID
        self.roomName = roomName
        self.identity = identity
        self.action = action
        self.error = error
    }
}

public struct RBACRole: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let rank: Int
    public let isSystem: Bool
    public let allow: [ACLPermission]?
    public let deny: [ACLPermission]?
    public let version: Int64
    public let createdAt: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case rank
        case isSystem = "is_system"
        case allow
        case deny
        case version
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        name: String,
        description: String? = nil,
        rank: Int,
        isSystem: Bool,
        allow: [ACLPermission]? = nil,
        deny: [ACLPermission]? = nil,
        version: Int64,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.rank = rank
        self.isSystem = isSystem
        self.allow = allow
        self.deny = deny
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct RBACRoleListResponse: Codable, Equatable, Sendable {
    public let roles: [RBACRole]

    public init(roles: [RBACRole]) {
        self.roles = roles
    }
}

public struct ChannelRoleOverride: Codable, Equatable, Identifiable, Sendable {
    public let roleID: String
    public let inheritToChildren: Bool
    public let allow: [ACLPermission]?
    public let deny: [ACLPermission]?

    public var id: String { roleID }

    enum CodingKeys: String, CodingKey {
        case roleID = "role_id"
        case inheritToChildren = "inherit_to_children"
        case allow
        case deny
    }

    public init(
        roleID: String,
        inheritToChildren: Bool = true,
        allow: [ACLPermission]? = nil,
        deny: [ACLPermission]? = nil
    ) {
        self.roleID = roleID
        self.inheritToChildren = inheritToChildren
        self.allow = allow
        self.deny = deny
    }
}

public struct InheritedChannelRoleOverride: Codable, Equatable, Identifiable, Sendable {
    public let sourceChannelID: String
    public let override: ChannelRoleOverride

    public var id: String { "\(sourceChannelID):\(override.roleID)" }

    enum CodingKeys: String, CodingKey {
        case sourceChannelID = "source_channel_id"
        case override
    }

    public init(sourceChannelID: String, override: ChannelRoleOverride) {
        self.sourceChannelID = sourceChannelID
        self.override = override
    }
}

public struct ChannelRoleOverridesResponse: Codable, Equatable, Sendable {
    public let channelID: String
    public let inheritParent: Bool
    public let overrides: [ChannelRoleOverride]
    public let inheritedOverrides: [InheritedChannelRoleOverride]
    public let version: Int64
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case inheritParent = "inherit_parent"
        case overrides
        case inheritedOverrides = "inherited_overrides"
        case version
        case updatedAt = "updated_at"
    }

    public init(
        channelID: String,
        inheritParent: Bool,
        overrides: [ChannelRoleOverride],
        inheritedOverrides: [InheritedChannelRoleOverride],
        version: Int64,
        updatedAt: String
    ) {
        self.channelID = channelID
        self.inheritParent = inheritParent
        self.overrides = overrides
        self.inheritedOverrides = inheritedOverrides
        self.version = version
        self.updatedAt = updatedAt
    }
}

public struct PutChannelRoleOverridesRequest: Codable, Equatable, Sendable {
    public let inheritParent: Bool?
    public let overrides: [ChannelRoleOverride]
    public let version: Int64?

    enum CodingKeys: String, CodingKey {
        case inheritParent = "inherit_parent"
        case overrides
        case version
    }

    public init(
        inheritParent: Bool?,
        overrides: [ChannelRoleOverride],
        version: Int64? = nil
    ) {
        self.inheritParent = inheritParent
        self.overrides = overrides
        self.version = version
    }
}

public struct PutChannelRoleOverridesResponse: Codable, Equatable, Sendable {
    public let channelID: String
    public let inheritParent: Bool
    public let overrides: [ChannelRoleOverride]
    public let inheritedOverrides: [InheritedChannelRoleOverride]
    public let version: Int64
    public let updatedAt: String
    public let affectedChannelIDs: [String]
    public let syncedParticipants: Int
    public let syncErrors: [ACLSyncError]

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case inheritParent = "inherit_parent"
        case overrides
        case inheritedOverrides = "inherited_overrides"
        case version
        case updatedAt = "updated_at"
        case affectedChannelIDs = "affected_channel_ids"
        case syncedParticipants = "synced_participants"
        case syncErrors = "sync_errors"
    }

    public var asOverridesResponse: ChannelRoleOverridesResponse {
        ChannelRoleOverridesResponse(
            channelID: channelID,
            inheritParent: inheritParent,
            overrides: overrides,
            inheritedOverrides: inheritedOverrides,
            version: version,
            updatedAt: updatedAt
        )
    }
}

/// Tri-state permission override choice for the Channel Role/ACL editor draft.
public enum ACLPermissionTriState: String, CaseIterable, Equatable, Sendable {
    case inherit
    case allow
    case deny
}

/// Isolated draft model for editing a channel's RBAC role overrides.
/// Mutations stay strictly inside the draft until `toPutRequest()` is submitted.
public struct ChannelRoleOverrideDraft: Equatable, Sendable {
    public struct RoleEntry: Equatable, Identifiable, Sendable {
        public let roleID: String
        public var inheritToChildren: Bool
        public var permissions: [ACLPermission: ACLPermissionTriState]

        public var id: String { roleID }

        public init(
            roleID: String,
            inheritToChildren: Bool = true,
            permissions: [ACLPermission: ACLPermissionTriState] = [:]
        ) {
            self.roleID = roleID
            self.inheritToChildren = inheritToChildren
            self.permissions = permissions
        }

        public init(from override: ChannelRoleOverride) {
            self.roleID = override.roleID
            self.inheritToChildren = override.inheritToChildren
            var map: [ACLPermission: ACLPermissionTriState] = [:]
            for perm in override.allow ?? [] {
                map[perm] = .allow
            }
            for perm in override.deny ?? [] {
                map[perm] = .deny
            }
            self.permissions = map
        }

        public func state(for permission: ACLPermission) -> ACLPermissionTriState {
            permissions[permission] ?? .inherit
        }

        public mutating func setState(_ state: ACLPermissionTriState, for permission: ACLPermission) {
            if state == .inherit {
                permissions.removeValue(forKey: permission)
            } else {
                permissions[permission] = state
            }
        }

        public func toOverride() -> ChannelRoleOverride {
            let allowList = ACLPermission.allCases.filter { permissions[$0] == .allow }
            let denyList = ACLPermission.allCases.filter { permissions[$0] == .deny }
            return ChannelRoleOverride(
                roleID: roleID,
                inheritToChildren: inheritToChildren,
                allow: allowList.isEmpty ? nil : allowList,
                deny: denyList.isEmpty ? nil : denyList
            )
        }
    }

    public let channelID: String
    public let baseVersion: Int64
    public let inheritedOverrides: [InheritedChannelRoleOverride]
    public var inheritParent: Bool
    public var entries: [RoleEntry]

    private let originalInheritParent: Bool
    private let originalEntries: [RoleEntry]

    public init(from response: ChannelRoleOverridesResponse) {
        self.channelID = response.channelID
        self.baseVersion = response.version
        self.inheritedOverrides = response.inheritedOverrides
        self.inheritParent = response.inheritParent
        let mapped = response.overrides.map(RoleEntry.init(from:))
        self.entries = mapped
        self.originalInheritParent = response.inheritParent
        self.originalEntries = mapped
    }

    public var isDirty: Bool {
        inheritParent != originalInheritParent || entries != originalEntries
    }

    public mutating func discardChanges() {
        inheritParent = originalInheritParent
        entries = originalEntries
    }

    public mutating func addRoleOverride(roleID: String) {
        guard !entries.contains(where: { $0.roleID == roleID }) else { return }
        entries.append(RoleEntry(roleID: roleID, inheritToChildren: true))
    }

    public mutating func removeRoleOverride(roleID: String) {
        entries.removeAll { $0.roleID == roleID }
    }

    public func toPutRequest() -> PutChannelRoleOverridesRequest {
        PutChannelRoleOverridesRequest(
            inheritParent: inheritParent,
            overrides: entries.map { $0.toOverride() },
            version: baseVersion > 0 ? baseVersion : nil
        )
    }
}

// MARK: - Registered Users (PR #355)

public enum RegisteredUserStatus: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case active
    case deactivated

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .active: return "Active"
        case .deactivated: return "Deactivated"
        }
    }
}

public struct RegisteredUser: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let identity: String
    public let displayName: String
    public let roles: [String]
    public let status: RegisteredUserStatus
    public let version: Int64
    public let createdAt: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case identity
        case displayName = "display_name"
        case roles
        case status
        case version
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        identity: String,
        displayName: String,
        roles: [String],
        status: RegisteredUserStatus,
        version: Int64,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.identity = identity
        self.displayName = displayName
        self.roles = roles
        self.status = status
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct RegisteredUserListResponse: Codable, Equatable, Sendable {
    public let users: [RegisteredUser]
    public let total: Int

    public init(users: [RegisteredUser], total: Int) {
        self.users = users
        self.total = total
    }
}

public struct CreateRegisteredUserRequest: Codable, Equatable, Sendable {
    public let id: String?
    public let identity: String
    public let displayName: String?
    public let roles: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case identity
        case displayName = "display_name"
        case roles
    }

    public init(
        id: String? = nil,
        identity: String,
        displayName: String? = nil,
        roles: [String]? = nil
    ) {
        self.id = id?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.identity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.roles = roles
    }
}

public struct UpdateRegisteredUserRequest: Codable, Equatable, Sendable {
    public let displayName: String?
    public let roles: [String]?
    public let status: RegisteredUserStatus?
    public let reason: String?
    public let version: Int64?

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case roles
        case status
        case reason
        case version
    }

    public init(
        displayName: String? = nil,
        roles: [String]? = nil,
        status: RegisteredUserStatus? = nil,
        reason: String? = nil,
        version: Int64? = nil
    ) {
        self.displayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.roles = roles
        self.status = status
        self.reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.version = version
    }
}

public struct RegisteredUserMutationResponse: Codable, Equatable, Sendable {
    public let id: String
    public let identity: String
    public let displayName: String
    public let roles: [String]
    public let status: RegisteredUserStatus
    public let version: Int64
    public let createdAt: String
    public let updatedAt: String
    public let revokedSessions: Int
    public let disconnectedRooms: [String]
    public let syncedRooms: Int
    public let syncErrors: [ACLSyncError]

    enum CodingKeys: String, CodingKey {
        case id
        case identity
        case displayName = "display_name"
        case roles
        case status
        case version
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case revokedSessions = "revoked_sessions"
        case disconnectedRooms = "disconnected_rooms"
        case syncedRooms = "synced_rooms"
        case syncErrors = "sync_errors"
    }

    public var asRegisteredUser: RegisteredUser {
        RegisteredUser(
            id: id,
            identity: identity,
            displayName: displayName,
            roles: roles,
            status: status,
            version: version,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

public struct DeleteRegisteredUserResponse: Codable, Equatable, Sendable {
    public let deleted: Bool
    public let userID: String
    public let identity: String
    public let revokedSessions: Int
    public let disconnectedRooms: [String]
    public let syncErrors: [ACLSyncError]

    enum CodingKeys: String, CodingKey {
        case deleted
        case userID = "user_id"
        case identity
        case revokedSessions = "revoked_sessions"
        case disconnectedRooms = "disconnected_rooms"
        case syncErrors = "sync_errors"
    }

    public init(
        deleted: Bool,
        userID: String,
        identity: String,
        revokedSessions: Int = 0,
        disconnectedRooms: [String] = [],
        syncErrors: [ACLSyncError] = []
    ) {
        self.deleted = deleted
        self.userID = userID
        self.identity = identity
        self.revokedSessions = revokedSessions
        self.disconnectedRooms = disconnectedRooms
        self.syncErrors = syncErrors
    }
}

// MARK: - Moderation Action Error

public enum MumboModerationActionError: Error, Equatable, LocalizedError, Sendable {
    case notConnected
    case invalidInput(String)
    case versionConflict(String)
    case serverError(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Mumbo server."
        case let .invalidInput(message):
            return message
        case let .versionConflict(message):
            return message
        case let .serverError(message):
            return message
        }
    }

    public var isVersionConflict: Bool {
        if case .versionConflict = self { return true }
        return false
    }
}

private extension String {
    var nonEmptyOrNil: String? {
        isEmpty ? nil : self
    }
}
