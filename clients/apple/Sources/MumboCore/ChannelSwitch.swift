import Foundation

/// LiveKit-independent ICE transport policy mapped onto `ConnectOptions.iceTransportPolicy`.
public enum MumboIceTransportPolicy: String, Codable, Equatable, Sendable {
    case all
    case relay
}

/// Options controlling LiveKit media-plane connection behavior.
public struct VoiceConnectionOptions: Equatable, Sendable {
    /// Enables LiveKit's single-peer-connection fast connect mode (`RoomOptions.singlePeerConnection`).
    /// Requires LiveKit OSS >= 1.9.2 (automatically falls back to dual peer connection on older servers).
    public var singlePeerConnection: Bool
    /// Enables automatic media/control reconnection after transient disconnects (default `true`).
    public var autoReconnect: Bool
    /// Forces all WebRTC media traffic through TURN/TCP(TLS) relay (`iceTransportPolicy: .relay`, default `false`).
    public var forceRelay: Bool

    /// Effective ICE transport policy derived from `forceRelay`.
    public var iceTransportPolicy: MumboIceTransportPolicy {
        forceRelay ? .relay : .all
    }

    public init(
        singlePeerConnection: Bool = true,
        autoReconnect: Bool = true,
        forceRelay: Bool = false
    ) {
        self.singlePeerConnection = singlePeerConnection
        self.autoReconnect = autoReconnect
        self.forceRelay = forceRelay
    }

    public static let `default` = VoiceConnectionOptions(
        singlePeerConnection: true,
        autoReconnect: true,
        forceRelay: false
    )
}

/// JSON payload carried by the server-originated `mumbo.channel.switch` LiveKit PerformRpc command.
/// `description` and `debugDescription` strictly redact `token` so raw JWTs never enter logs or errors.
public struct ChannelSwitchCommand: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let rpcMethod = "mumbo.channel.switch"

    public let requestID: String
    public let sourceRoom: String
    public let targetChannelID: String
    public let targetRoomName: String
    public let url: String
    public let token: String
    public let reason: String?
    public let issuedAt: String
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case sourceRoom = "source_room"
        case targetChannelID = "target_channel_id"
        case targetRoomName = "target_room_name"
        case url
        case token
        case reason
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
    }

    public init(
        requestID: String,
        sourceRoom: String,
        targetChannelID: String,
        targetRoomName: String,
        url: String,
        token: String,
        reason: String? = nil,
        issuedAt: String,
        expiresAt: String
    ) {
        self.requestID = requestID
        self.sourceRoom = sourceRoom
        self.targetChannelID = targetChannelID
        self.targetRoomName = targetRoomName
        self.url = url
        self.token = token
        self.reason = reason
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }

    public var description: String {
        "ChannelSwitchCommand(requestID: \(requestID), sourceRoom: \(sourceRoom), targetChannelID: \(targetChannelID), targetRoomName: \(targetRoomName), url: \(url), token: <redacted>, expiresAt: \(expiresAt))"
    }

    public var debugDescription: String {
        description
    }

    public func asJoinTokenResponse(identity: String, displayName: String) -> JoinTokenResponse {
        JoinTokenResponse(
            url: url,
            token: token,
            channelID: targetChannelID,
            roomName: targetRoomName,
            identity: identity,
            displayName: displayName,
            expiresAt: expiresAt
        )
    }
}

/// JSON acknowledgement returned from the `mumbo.channel.switch` RPC handler.
public struct ChannelSwitchAck: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let requestID: String
    public let targetChannelID: String?
    public let targetRoomName: String?
    public let errorCode: String?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case accepted
        case requestID = "request_id"
        case targetChannelID = "target_channel_id"
        case targetRoomName = "target_room_name"
        case errorCode = "error_code"
        case message
    }

    public init(
        accepted: Bool,
        requestID: String,
        targetChannelID: String? = nil,
        targetRoomName: String? = nil,
        errorCode: String? = nil,
        message: String? = nil
    ) {
        self.accepted = accepted
        self.requestID = requestID
        self.targetChannelID = targetChannelID
        self.targetRoomName = targetRoomName
        self.errorCode = errorCode
        self.message = message
    }

    public static func accepted(for command: ChannelSwitchCommand) -> ChannelSwitchAck {
        ChannelSwitchAck(
            accepted: true,
            requestID: command.requestID,
            targetChannelID: command.targetChannelID,
            targetRoomName: command.targetRoomName
        )
    }

    public static func rejected(requestID: String, error: ChannelSwitchValidationError) -> ChannelSwitchAck {
        ChannelSwitchAck(
            accepted: false,
            requestID: requestID,
            errorCode: error.code,
            message: error.errorDescription
        )
    }
}

/// Redacted validation errors returned when rejecting an untrusted, stale, or malformed switch RPC.
/// Descriptions never include raw JWTs or raw RPC payloads.
public enum ChannelSwitchValidationError: Error, LocalizedError, Equatable, Sendable {
    case invalidPayload
    case untrustedCaller
    case missingRequiredField(String)
    case sourceRoomMismatch
    case invalidURL
    case untrustedOrigin
    case invalidTimestamp
    case expired
    case ttlTooLong
    case duplicateRequest

    public var code: String {
        switch self {
        case .invalidPayload: return "invalid_payload"
        case .untrustedCaller: return "untrusted_caller"
        case .missingRequiredField: return "missing_field"
        case .sourceRoomMismatch: return "source_room_mismatch"
        case .invalidURL: return "invalid_url"
        case .untrustedOrigin: return "untrusted_origin"
        case .invalidTimestamp: return "invalid_timestamp"
        case .expired: return "expired"
        case .ttlTooLong: return "ttl_too_long"
        case .duplicateRequest: return "duplicate_request"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidPayload:
            return "Channel switch RPC payload is invalid JSON"
        case .untrustedCaller:
            return "Channel switch RPC caller is not a trusted server origin"
        case let .missingRequiredField(field):
            return "Channel switch RPC missing required field: \(field)"
        case .sourceRoomMismatch:
            return "Channel switch RPC source room does not match the active room"
        case .invalidURL:
            return "Channel switch RPC contains an invalid LiveKit WebSocket URL"
        case .untrustedOrigin:
            return "Channel switch RPC target server origin does not match active session"
        case .invalidTimestamp:
            return "Channel switch RPC contains invalid issued_at or expires_at timestamps"
        case .expired:
            return "Channel switch RPC command has expired"
        case .ttlTooLong:
            return "Channel switch RPC token TTL exceeds the 60s maximum"
        case .duplicateRequest:
            return "Channel switch RPC request_id has already been processed"
        }
    }
}

/// Validates incoming `mumbo.channel.switch` PerformRpc commands against LiveKit OSS v1.14.1's
/// server-originated RPC semantics, short-TTL constraints, origin matching, and replay protection.
public struct ChannelSwitchValidator: Sendable {
    public static let defaultMaxTokenTTL: TimeInterval = 60.0
    public static let defaultMaxClockSkew: TimeInterval = 5.0
    public static let defaultMaxRememberedRequests = 128

    public let maxTokenTTL: TimeInterval
    public let maxClockSkew: TimeInterval
    public let maxRememberedRequests: Int

    private var rememberedOrder: [String] = []
    private var rememberedSet: Set<String> = []

    public init(
        maxTokenTTL: TimeInterval = defaultMaxTokenTTL,
        maxClockSkew: TimeInterval = defaultMaxClockSkew,
        maxRememberedRequests: Int = defaultMaxRememberedRequests
    ) {
        self.maxTokenTTL = maxTokenTTL
        self.maxClockSkew = maxClockSkew
        self.maxRememberedRequests = max(1, maxRememberedRequests)
    }

    public mutating func reset() {
        rememberedOrder.removeAll()
        rememberedSet.removeAll()
    }

    public mutating func validate(
        payload: String,
        callerIdentity: String,
        rpcRequestID: String,
        activeRoomName: String,
        activeServerURL: String?,
        localIdentity: String?,
        remoteParticipantIdentities: Set<String>,
        now: Date = Date()
    ) throws -> ChannelSwitchCommand {
        // LiveKit OSS v1.14.1 sets DataPacket.ParticipantIdentity = requestId (a UUID)
        // for server-originated RoomService.PerformRpc (pkg/rtc/participant.go:5164,5198-5209).
        // Hidden participants sending DataPacket_RpcRequest have ParticipantIdentity rewritten
        // to "" by the SFU (pkg/rtc/participant.go:2946-2951), so empty callerIdentity MUST be rejected.
        let trimmedCaller = callerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRPCID = rpcRequestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCaller.isEmpty,
              !trimmedRPCID.isEmpty,
              trimmedCaller == trimmedRPCID,
              UUID(uuidString: trimmedRPCID) != nil else {
            throw ChannelSwitchValidationError.untrustedCaller
        }
        if let localIdentity, !localIdentity.isEmpty, trimmedCaller == localIdentity {
            throw ChannelSwitchValidationError.untrustedCaller
        }
        if remoteParticipantIdentities.contains(trimmedCaller) {
            throw ChannelSwitchValidationError.untrustedCaller
        }

        guard let data = payload.data(using: .utf8),
              let command = try? JSONDecoder().decode(ChannelSwitchCommand.self, from: data) else {
            throw ChannelSwitchValidationError.invalidPayload
        }

        try Self.requireNonEmpty(command.requestID, field: "request_id")
        try Self.requireNonEmpty(command.sourceRoom, field: "source_room")
        try Self.requireNonEmpty(command.targetChannelID, field: "target_channel_id")
        try Self.requireNonEmpty(command.targetRoomName, field: "target_room_name")
        try Self.requireNonEmpty(command.url, field: "url")
        try Self.requireNonEmpty(command.token, field: "token")
        try Self.requireNonEmpty(command.issuedAt, field: "issued_at")
        try Self.requireNonEmpty(command.expiresAt, field: "expires_at")

        guard command.sourceRoom == activeRoomName else {
            throw ChannelSwitchValidationError.sourceRoomMismatch
        }

        guard let targetURL = URL(string: command.url),
              let targetOrigin = Self.normalizedWebSocketOrigin(for: targetURL) else {
            throw ChannelSwitchValidationError.invalidURL
        }
        if let activeServerURL, !activeServerURL.isEmpty,
           let activeURL = URL(string: activeServerURL),
           let activeOrigin = Self.normalizedWebSocketOrigin(for: activeURL),
           targetOrigin != activeOrigin {
            throw ChannelSwitchValidationError.untrustedOrigin
        }

        guard let issuedAt = Self.parseISO8601(command.issuedAt),
              let expiresAt = Self.parseISO8601(command.expiresAt) else {
            throw ChannelSwitchValidationError.invalidTimestamp
        }

        let declaredTTL = expiresAt.timeIntervalSince(issuedAt)
        guard declaredTTL > 0 else {
            throw ChannelSwitchValidationError.invalidTimestamp
        }
        guard declaredTTL <= maxTokenTTL else {
            throw ChannelSwitchValidationError.ttlTooLong
        }
        guard issuedAt.timeIntervalSince(now) <= maxClockSkew else {
            throw ChannelSwitchValidationError.invalidTimestamp
        }
        guard expiresAt.timeIntervalSince(now) > -maxClockSkew else {
            throw ChannelSwitchValidationError.expired
        }
        guard expiresAt.timeIntervalSince(now) <= maxTokenTTL + maxClockSkew else {
            throw ChannelSwitchValidationError.ttlTooLong
        }

        guard !rememberedSet.contains(command.requestID) else {
            throw ChannelSwitchValidationError.duplicateRequest
        }
        rememberedSet.insert(command.requestID)
        rememberedOrder.append(command.requestID)
        if rememberedOrder.count > maxRememberedRequests {
            let evicted = rememberedOrder.removeFirst()
            rememberedSet.remove(evicted)
        }

        return command
    }

    private static func requireNonEmpty(_ value: String, field: String) throws {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ChannelSwitchValidationError.missingRequiredField(field)
        }
    }

    private static func normalizedWebSocketOrigin(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let port = url.port ?? (scheme == "wss" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}
