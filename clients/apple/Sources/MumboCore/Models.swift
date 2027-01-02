import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Control Plane DTOs (aligned with protocol/openapi.yaml)

public struct HealthResponse: Codable, Equatable, Sendable {
    public let status: String

    public init(status: String) {
        self.status = status
    }
}

/// Compact anonymous status probe payload aligned with `GET /api/v1/status`.
/// `activeUsers` and `maxUsers` are omitted (`nil`) when `MUMBO_STATUS_EXPOSE_COUNTS=false`.
/// `activeUsers` is also omitted (`nil`) when `MUMBO_PUBLIC_STATS_ENABLED=false`.
public struct MumboPublicStatus: Codable, Equatable, Sendable {
    public let status: String
    public let version: String
    public let channelCount: Int
    public let activeUsers: Int?
    public let maxUsers: Int?
    public let allowAnonymous: Bool
    public let serverLoopbackEnabled: Bool?
    public let serverTime: String

    public var isFull: Bool {
        guard let activeUsers, let maxUsers, maxUsers > 0 else { return false }
        return activeUsers >= maxUsers
    }

    /// Compact badge text for online user counts (`"N"` or `"N/Max"`).
    /// Returns `nil` when `activeUsers` is omitted (`nil`) so privacy-disabled
    /// servers never fabricate `"0"`.
    public var formattedOnlineUsersBadge: String? {
        guard let activeUsers else { return nil }
        if let maxUsers, maxUsers > 0 {
            return "\(activeUsers)/\(maxUsers)"
        }
        return "\(activeUsers)"
    }

    /// VoiceOver accessibility description for online user counts (`"0 online"`,
    /// `"1 online"`, `"N online"`, or `"N of Max online"`). Returns `nil` when
    /// `activeUsers` is omitted (`nil`).
    public var formattedOnlineUsersAccessibilityLabel: String? {
        guard let activeUsers else { return nil }
        if let maxUsers, maxUsers > 0 {
            return "\(activeUsers) of \(maxUsers) online"
        }
        return "\(activeUsers) online"
    }

    public var isServerLoopbackEnabled: Bool {
        serverLoopbackEnabled ?? false
    }

    enum CodingKeys: String, CodingKey {
        case status
        case version
        case channelCount = "channel_count"
        case activeUsers = "active_users"
        case maxUsers = "max_users"
        case allowAnonymous = "allow_anonymous"
        case serverLoopbackEnabled = "server_loopback_enabled"
        case serverTime = "server_time"
    }

    public init(
        status: String,
        version: String,
        channelCount: Int,
        activeUsers: Int? = nil,
        maxUsers: Int? = nil,
        allowAnonymous: Bool = true,
        serverLoopbackEnabled: Bool? = nil,
        serverTime: String
    ) {
        self.status = status
        self.version = version
        self.channelCount = channelCount
        self.activeUsers = activeUsers
        self.maxUsers = maxUsers
        self.allowAnonymous = allowAnonymous
        self.serverLoopbackEnabled = serverLoopbackEnabled
        self.serverTime = serverTime
    }
}

/// Result of probing `GET /api/v1/status`, distinguishing initial TCP/TLS
/// handshake probes from reused keep-alive connection probes.
public struct MumboStatusProbeResult: Equatable, Sendable {
    public let status: MumboPublicStatus
    public let rttMs: Int
    public let isReusedConnection: Bool
    public let handshakeMs: Int?

    public init(
        status: MumboPublicStatus,
        rttMs: Int,
        isReusedConnection: Bool = false,
        handshakeMs: Int? = nil
    ) {
        self.status = status
        self.rttMs = max(0, rttMs)
        self.isReusedConnection = isReusedConnection
        self.handshakeMs = handshakeMs.map { max(0, $0) }
    }
}

/// Result of probing `GET /healthz`, distinguishing initial TCP/TLS
/// handshake probes from reused keep-alive connection probes.
public struct MumboHealthProbeResult: Equatable, Sendable {
    public let rttMs: Int
    public let isReusedConnection: Bool
    public let handshakeMs: Int?

    public init(
        rttMs: Int,
        isReusedConnection: Bool = false,
        handshakeMs: Int? = nil
    ) {
        self.rttMs = max(0, rttMs)
        self.isReusedConnection = isReusedConnection
        self.handshakeMs = handshakeMs.map { max(0, $0) }
    }
}

/// Server retention policy metadata advertised by `GET /api/v1/server`.
public struct MumboRetentionPolicy: Codable, Equatable, Sendable {
    public let messageRetentionSeconds: Int64
    public let attachmentRetentionSeconds: Int64
    public let maxRetentionSeconds: Int64

    enum CodingKeys: String, CodingKey {
        case messageRetentionSeconds = "message_retention_seconds"
        case attachmentRetentionSeconds = "attachment_retention_seconds"
        case maxRetentionSeconds = "max_retention_seconds"
    }

    public init(
        messageRetentionSeconds: Int64,
        attachmentRetentionSeconds: Int64,
        maxRetentionSeconds: Int64
    ) {
        self.messageRetentionSeconds = messageRetentionSeconds
        self.attachmentRetentionSeconds = attachmentRetentionSeconds
        self.maxRetentionSeconds = maxRetentionSeconds
    }

    public var attachmentRetentionDays: Int {
        max(1, Int((Double(attachmentRetentionSeconds) / 86_400.0).rounded()))
    }
}

/// Downlink audio mode (ADR-0009).
/// Forward-compatible wire decoding maps unknown future values to `.direct`.
public enum MumboDownlinkAudioMode: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case mixed
    case direct

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case Self.mixed.rawValue:
            self = .mixed
        case Self.direct.rawValue:
            self = .direct
        default:
            self = .direct
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Reason why the effective downlink audio mode was resolved (ADR-0009 §3).
/// Forward-compatible: unknown wire strings decode as `.unknown(raw)` instead of failing decoding.
public enum MumboAudioMixReason: Equatable, Hashable, Sendable, Codable {
    case `default`
    case e2ee
    case mixerUnavailable
    case clientOverride
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .default: return "default"
        case .e2ee: return "e2ee"
        case .mixerUnavailable: return "mixer_unavailable"
        case .clientOverride: return "client_override"
        case let .unknown(value): return value
        }
    }

    public var isUnknown: Bool {
        if case .unknown = self {
            return true
        }
        return false
    }

    public init(rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "default":
            self = .default
        case "e2ee":
            self = .e2ee
        case "mixer_unavailable":
            self = .mixerUnavailable
        case "client_override":
            self = .clientOverride
        default:
            self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Mixer preference synchronization state (ADR-0009 §5 / OpenAPI `AudioMixSyncState`).
public enum MumboAudioMixSyncState: Equatable, Hashable, Sendable, Codable {
    case applied
    case pending
    case unavailable
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .applied: return "applied"
        case .pending: return "pending"
        case .unavailable: return "unavailable"
        case let .unknown(value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "applied":
            self = .applied
        case "pending":
            self = .pending
        case "unavailable":
            self = .unavailable
        default:
            self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Non-sensitive server feature capabilities advertised on `GET /api/v1/server` (ADR-0009).
public struct MumboServerCapabilities: Codable, Equatable, Hashable, Sendable {
    public let serverAudioMix: Bool
    public let defaultDownlinkAudioMode: MumboDownlinkAudioMode

    enum CodingKeys: String, CodingKey {
        case serverAudioMix = "server_audio_mix"
        case defaultDownlinkAudioMode = "default_downlink_audio_mode"
    }

    public init(
        serverAudioMix: Bool = false,
        defaultDownlinkAudioMode: MumboDownlinkAudioMode = .direct
    ) {
        self.serverAudioMix = serverAudioMix
        self.defaultDownlinkAudioMode = defaultDownlinkAudioMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let serverAudioMix = (try? container.decodeIfPresent(Bool.self, forKey: .serverAudioMix)) ?? false
        let rawMode = (try? container.decodeIfPresent(MumboDownlinkAudioMode.self, forKey: .defaultDownlinkAudioMode)) ?? .direct
        self.serverAudioMix = serverAudioMix
        self.defaultDownlinkAudioMode = serverAudioMix ? rawMode : .direct
    }
}

/// Effective server-side mixed downlink audio descriptor returned in `JoinTokenResponse.audio_mix` (ADR-0009).
public struct MumboAudioMixInfo: Codable, Equatable, Hashable, Sendable {
    public static let defaultMixerIdentity = "mumbo-mixer"
    public static let mixTrackPrefix = "mumbo-mix:"
    public static let defaultSampleRateHz = 48_000
    public static let defaultChannels = 2

    public let mode: MumboDownlinkAudioMode
    public let reason: MumboAudioMixReason
    public let mixerIdentity: String
    public let mixTrackName: String
    public let sampleRateHz: Int
    public let channels: Int

    public static func defaultMixTrackName(for listenerIdentity: String) -> String {
        "\(mixTrackPrefix)\(listenerIdentity)"
    }

    /// Forward-compatible effective mode: any unknown mode/reason or non-mixed reason degrades to `.direct`.
    public var effectiveMode: MumboDownlinkAudioMode {
        guard mode == .mixed, !reason.isUnknown else {
            return .direct
        }
        switch reason {
        case .default:
            return .mixed
        case .e2ee, .mixerUnavailable, .clientOverride, .unknown:
            return .direct
        }
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case reason
        case mixerIdentity = "mixer_identity"
        case mixTrackName = "mix_track_name"
        case sampleRateHz = "sample_rate_hz"
        case channels
    }

    public init(
        mode: MumboDownlinkAudioMode,
        reason: MumboAudioMixReason,
        mixerIdentity: String = defaultMixerIdentity,
        mixTrackName: String,
        sampleRateHz: Int = defaultSampleRateHz,
        channels: Int = defaultChannels
    ) {
        self.mode = mode
        self.reason = reason
        let trimmedMixer = mixerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mixerIdentity = trimmedMixer.isEmpty ? Self.defaultMixerIdentity : trimmedMixer
        self.mixTrackName = mixTrackName
        self.sampleRateHz = sampleRateHz > 0 ? sampleRateHz : Self.defaultSampleRateHz
        self.channels = channels > 0 ? channels : Self.defaultChannels
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedReason = (try? container.decodeIfPresent(MumboAudioMixReason.self, forKey: .reason)) ?? .mixerUnavailable
        let decodedMode = (try? container.decodeIfPresent(MumboDownlinkAudioMode.self, forKey: .mode)) ?? .direct
        self.reason = decodedReason
        self.mode = decodedReason.isUnknown ? .direct : decodedMode
        let rawMixer = (try? container.decodeIfPresent(String.self, forKey: .mixerIdentity))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.mixerIdentity = (rawMixer?.isEmpty == false) ? rawMixer! : Self.defaultMixerIdentity
        self.mixTrackName = (try? container.decodeIfPresent(String.self, forKey: .mixTrackName)) ?? ""
        let sr = (try? container.decodeIfPresent(Int.self, forKey: .sampleRateHz)) ?? Self.defaultSampleRateHz
        self.sampleRateHz = sr > 0 ? sr : Self.defaultSampleRateHz
        let ch = (try? container.decodeIfPresent(Int.self, forKey: .channels)) ?? Self.defaultChannels
        self.channels = ch > 0 ? ch : Self.defaultChannels
    }
}

/// Per-speaker preference in `AudioMixPreferences` / `AudioMixPreferencesUpdate` (OpenAPI `AudioMixSpeakerPreference`).
public struct MumboAudioMixSpeakerPreference: Codable, Equatable, Hashable, Sendable {
    public static let maxSpeakerMapEntries = 128
    public static let maxSpeakerKeyUTF8Bytes = 128

    public var volume: Double
    public var muted: Bool
    public var split: Bool

    enum CodingKeys: String, CodingKey {
        case volume
        case muted
        case split
    }

    public init(
        volume: Double = ParticipantAudioPreference.defaultVolume,
        muted: Bool = false,
        split: Bool = false
    ) {
        self.volume = ParticipantAudioPreference.clampVolume(volume)
        self.muted = muted
        self.split = split
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawVolume = (try? container.decodeIfPresent(Double.self, forKey: .volume)) ?? ParticipantAudioPreference.defaultVolume
        self.volume = ParticipantAudioPreference.clampVolume(rawVolume)
        self.muted = (try? container.decodeIfPresent(Bool.self, forKey: .muted)) ?? false
        self.split = (try? container.decodeIfPresent(Bool.self, forKey: .split)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ParticipantAudioPreference.clampVolume(volume), forKey: .volume)
        try container.encode(muted, forKey: .muted)
        try container.encode(split, forKey: .split)
    }

    public var isDefault: Bool {
        abs(ParticipantAudioPreference.clampVolume(volume) - ParticipantAudioPreference.defaultVolume) <= 0.000_001
            && !muted
            && !split
    }

    /// Validates speaker map keys against ADR-0009 / OpenAPI `AudioMixSpeakerMap`:
    /// 1..128 UTF-8 bytes, no leading/trailing whitespace, no ASCII control characters,
    /// and never the reserved `mumbo-mixer` identity (case-insensitive).
    public static func isValidSpeakerKey(
        _ key: String,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> Bool {
        guard !key.isEmpty, key.utf8.count <= maxSpeakerKeyUTF8Bytes else {
            return false
        }
        if key != key.trimmingCharacters(in: .whitespacesAndNewlines) {
            return false
        }
        if key.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return false
        }
        let lower = key.lowercased()
        if lower == MumboAudioMixInfo.defaultMixerIdentity {
            return false
        }
        let normalizedMixer = mixerIdentity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedMixer.isEmpty && lower == normalizedMixer {
            return false
        }
        return true
    }

    /// Sanitizes and bounds a speaker preference map to OpenAPI `AudioMixSpeakerMap` limits (`<= 128` entries).
    public static func sanitizedSpeakerMap(
        _ map: [String: MumboAudioMixSpeakerPreference],
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> [String: MumboAudioMixSpeakerPreference] {
        var valid: [(String, MumboAudioMixSpeakerPreference)] = []
        valid.reserveCapacity(min(map.count, maxSpeakerMapEntries))
        for (key, pref) in map {
            guard isValidSpeakerKey(key, mixerIdentity: mixerIdentity) else { continue }
            let sanitized = MumboAudioMixSpeakerPreference(
                volume: pref.volume,
                muted: pref.muted,
                split: pref.split
            )
            valid.append((key, sanitized))
        }
        if valid.count > maxSpeakerMapEntries {
            valid.sort { lhs, rhs in
                if lhs.1.split != rhs.1.split { return lhs.1.split && !rhs.1.split }
                if lhs.1.muted != rhs.1.muted { return lhs.1.muted && !rhs.1.muted }
                return lhs.0 < rhs.0
            }
            valid = Array(valid.prefix(maxSpeakerMapEntries))
        }
        var result: [String: MumboAudioMixSpeakerPreference] = [:]
        result.reserveCapacity(valid.count)
        for (key, pref) in valid {
            result[key] = pref
        }
        return result
    }
}

/// Response payload for `GET / PUT / DELETE /api/v1/channels/{id}/audio-mix/preferences`.
public struct MumboAudioMixPreferences: Codable, Equatable, Hashable, Sendable {
    public let channelID: String
    public let roomName: String
    public let listenerIdentity: String
    public let mode: MumboDownlinkAudioMode
    public let reason: MumboAudioMixReason
    public let preferredMode: MumboDownlinkAudioMode?
    public let mixerIdentity: String
    public let mixTrackName: String
    public let sampleRateHz: Int
    public let channels: Int
    public let speakers: [String: MumboAudioMixSpeakerPreference]
    public let revision: Int64
    public let appliedRevision: Int64
    public let syncState: MumboAudioMixSyncState
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case roomName = "room_name"
        case listenerIdentity = "listener_identity"
        case mode
        case reason
        case preferredMode = "preferred_mode"
        case mixerIdentity = "mixer_identity"
        case mixTrackName = "mix_track_name"
        case sampleRateHz = "sample_rate_hz"
        case channels
        case speakers
        case revision
        case appliedRevision = "applied_revision"
        case syncState = "sync_state"
        case updatedAt = "updated_at"
    }

    public init(
        channelID: String,
        roomName: String,
        listenerIdentity: String,
        mode: MumboDownlinkAudioMode,
        reason: MumboAudioMixReason,
        preferredMode: MumboDownlinkAudioMode? = nil,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity,
        mixTrackName: String,
        sampleRateHz: Int = MumboAudioMixInfo.defaultSampleRateHz,
        channels: Int = MumboAudioMixInfo.defaultChannels,
        speakers: [String: MumboAudioMixSpeakerPreference] = [:],
        revision: Int64 = 0,
        appliedRevision: Int64 = 0,
        syncState: MumboAudioMixSyncState = .applied,
        updatedAt: String? = nil
    ) {
        self.channelID = channelID
        self.roomName = roomName
        self.listenerIdentity = listenerIdentity
        self.mode = mode
        self.reason = reason
        self.preferredMode = preferredMode
        self.mixerIdentity = mixerIdentity
        self.mixTrackName = mixTrackName
        self.sampleRateHz = sampleRateHz
        self.channels = channels
        self.speakers = speakers
        self.revision = revision
        self.appliedRevision = appliedRevision
        self.syncState = syncState
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.channelID = try container.decode(String.self, forKey: .channelID)
        self.roomName = try container.decode(String.self, forKey: .roomName)
        self.listenerIdentity = try container.decode(String.self, forKey: .listenerIdentity)
        let decodedReason = (try? container.decodeIfPresent(MumboAudioMixReason.self, forKey: .reason)) ?? .mixerUnavailable
        let decodedMode = (try? container.decodeIfPresent(MumboDownlinkAudioMode.self, forKey: .mode)) ?? .direct
        self.reason = decodedReason
        self.mode = decodedReason.isUnknown ? .direct : decodedMode
        self.preferredMode = try container.decodeIfPresent(MumboDownlinkAudioMode.self, forKey: .preferredMode)
        let rawMixer = (try? container.decodeIfPresent(String.self, forKey: .mixerIdentity))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.mixerIdentity = (rawMixer?.isEmpty == false) ? rawMixer! : MumboAudioMixInfo.defaultMixerIdentity
        self.mixTrackName = (try? container.decodeIfPresent(String.self, forKey: .mixTrackName)) ?? ""
        self.sampleRateHz = (try? container.decodeIfPresent(Int.self, forKey: .sampleRateHz)) ?? MumboAudioMixInfo.defaultSampleRateHz
        self.channels = (try? container.decodeIfPresent(Int.self, forKey: .channels)) ?? MumboAudioMixInfo.defaultChannels
        self.speakers = (try? container.decodeIfPresent([String: MumboAudioMixSpeakerPreference].self, forKey: .speakers)) ?? [:]
        self.revision = (try? container.decodeIfPresent(Int64.self, forKey: .revision)) ?? 0
        self.appliedRevision = (try? container.decodeIfPresent(Int64.self, forKey: .appliedRevision)) ?? 0
        self.syncState = (try? container.decodeIfPresent(MumboAudioMixSyncState.self, forKey: .syncState)) ?? .unavailable
        self.updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

/// Request payload for `PUT /api/v1/channels/{id}/audio-mix/preferences`.
public struct MumboAudioMixPreferencesUpdate: Codable, Equatable, Hashable, Sendable {
    public let identity: String?
    public let mode: MumboDownlinkAudioMode?
    public let speakers: [String: MumboAudioMixSpeakerPreference]?

    enum CodingKeys: String, CodingKey {
        case identity
        case mode
        case speakers
    }

    public init(
        identity: String? = nil,
        mode: MumboDownlinkAudioMode? = nil,
        speakers: [String: MumboAudioMixSpeakerPreference]? = nil
    ) {
        self.identity = identity
        self.mode = mode
        self.speakers = speakers.map { MumboAudioMixSpeakerPreference.sanitizedSpeakerMap($0) }
    }
}

public struct MumboServerInfo: Codable, Equatable, Sendable {
    public let serverID: String?
    public let name: String
    public let version: String
    public let protocolVersion: String
    public let livekitURL: String?
    public let rootChannelID: String
    public let channelCount: Int
    public let mcpEndpoint: String?
    public let serverLoopbackEnabled: Bool?
    public let retentionPolicy: MumboRetentionPolicy?
    public let authMode: String?
    public let allowLocalAccounts: Bool?
    public let guestDirectMessages: Bool?
    public let adminAPIAvailable: Bool?
    public let capabilities: MumboServerCapabilities?

    public var isServerLoopbackEnabled: Bool {
        serverLoopbackEnabled ?? false
    }

    public var supportsServerAudioMix: Bool {
        capabilities?.serverAudioMix ?? false
    }

    public var defaultDownlinkAudioMode: MumboDownlinkAudioMode {
        guard supportsServerAudioMix else { return .direct }
        return capabilities?.defaultDownlinkAudioMode ?? .direct
    }

    public var normalizedAuthMode: String? {
        guard let trimmed = authMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public var requiresPassphraseForAccountRegistration: Bool {
        normalizedAuthMode == "passphrase"
    }

    public var requiresInviteForAccountRegistration: Bool {
        normalizedAuthMode == "invite_only"
    }

    public var areLocalAccountsExplicitlyDisabled: Bool {
        allowLocalAccounts == false
    }

    public var areGuestDirectMessagesExplicitlyDisabled: Bool {
        guestDirectMessages == false
    }

    public var isAdminAPIExplicitlyUnavailable: Bool {
        adminAPIAvailable == false
    }

    enum CodingKeys: String, CodingKey {
        case serverID = "server_id"
        case name
        case version
        case protocolVersion = "protocol_version"
        case livekitURL = "livekit_url"
        case rootChannelID = "root_channel_id"
        case channelCount = "channel_count"
        case mcpEndpoint = "mcp_endpoint"
        case serverLoopbackEnabled = "server_loopback_enabled"
        case retentionPolicy = "retention_policy"
        case authMode = "auth_mode"
        case allowLocalAccounts = "allow_local_accounts"
        case guestDirectMessages = "guest_direct_messages"
        case adminAPIAvailable = "admin_api_available"
        case capabilities
    }

    public init(
        name: String,
        version: String,
        protocolVersion: String,
        livekitURL: String? = nil,
        rootChannelID: String,
        channelCount: Int,
        mcpEndpoint: String? = nil,
        serverID: String? = nil,
        serverLoopbackEnabled: Bool? = nil,
        retentionPolicy: MumboRetentionPolicy? = nil,
        authMode: String? = nil,
        allowLocalAccounts: Bool? = nil,
        guestDirectMessages: Bool? = nil,
        adminAPIAvailable: Bool? = nil,
        capabilities: MumboServerCapabilities? = nil
    ) {
        self.serverID = serverID
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
        self.livekitURL = livekitURL
        self.rootChannelID = rootChannelID
        self.channelCount = channelCount
        self.mcpEndpoint = mcpEndpoint
        self.serverLoopbackEnabled = serverLoopbackEnabled
        self.retentionPolicy = retentionPolicy
        self.authMode = authMode
        self.allowLocalAccounts = allowLocalAccounts
        self.guestDirectMessages = guestDirectMessages
        self.adminAPIAvailable = adminAPIAvailable
        self.capabilities = capabilities
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.serverID = try container.decodeIfPresent(String.self, forKey: .serverID)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
        self.protocolVersion = try container.decode(String.self, forKey: .protocolVersion)
        self.livekitURL = try container.decodeIfPresent(String.self, forKey: .livekitURL)
        self.rootChannelID = try container.decode(String.self, forKey: .rootChannelID)
        self.channelCount = try container.decode(Int.self, forKey: .channelCount)
        self.mcpEndpoint = try container.decodeIfPresent(String.self, forKey: .mcpEndpoint)
        self.serverLoopbackEnabled = try container.decodeIfPresent(Bool.self, forKey: .serverLoopbackEnabled)
        self.retentionPolicy = try container.decodeIfPresent(MumboRetentionPolicy.self, forKey: .retentionPolicy)
        self.authMode = try container.decodeIfPresent(String.self, forKey: .authMode)
        self.allowLocalAccounts = try container.decodeIfPresent(Bool.self, forKey: .allowLocalAccounts)
        self.guestDirectMessages = try container.decodeIfPresent(Bool.self, forKey: .guestDirectMessages)
        self.adminAPIAvailable = try container.decodeIfPresent(Bool.self, forKey: .adminAPIAvailable)
        self.capabilities = try container.decodeIfPresent(MumboServerCapabilities.self, forKey: .capabilities)
    }
}

/// Evaluated per-channel ACL permissions summary returned in `my_permissions`.
public struct EffectivePermissions: Codable, Equatable, Hashable, Sendable {
    public let traverse: Bool
    public let enter: Bool
    public let speak: Bool
    public let textMessage: Bool
    public let screenShare: Bool
    public let screenShareAudio: Bool
    public let camera: Bool
    public let writeACL: Bool
    public let move: Bool
    public let manageMessages: Bool
    public let createInvite: Bool

    enum CodingKeys: String, CodingKey {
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
    }

    public init(
        traverse: Bool = true,
        enter: Bool = true,
        speak: Bool = true,
        textMessage: Bool = true,
        screenShare: Bool = false,
        screenShareAudio: Bool = false,
        camera: Bool = false,
        writeACL: Bool = false,
        move: Bool = false,
        manageMessages: Bool = false,
        createInvite: Bool = false
    ) {
        self.traverse = traverse
        self.enter = enter
        self.speak = speak
        self.textMessage = textMessage
        self.screenShare = screenShare
        self.screenShareAudio = screenShareAudio
        self.camera = camera
        self.writeACL = writeACL
        self.move = move
        self.manageMessages = manageMessages
        self.createInvite = createInvite
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.traverse = try container.decode(Bool.self, forKey: .traverse)
        self.enter = try container.decode(Bool.self, forKey: .enter)
        self.speak = try container.decode(Bool.self, forKey: .speak)
        self.textMessage = try container.decode(Bool.self, forKey: .textMessage)
        self.screenShare = try container.decode(Bool.self, forKey: .screenShare)
        self.screenShareAudio = try container.decode(Bool.self, forKey: .screenShareAudio)
        self.camera = try container.decode(Bool.self, forKey: .camera)
        self.writeACL = try container.decode(Bool.self, forKey: .writeACL)
        self.move = try container.decodeIfPresent(Bool.self, forKey: .move) ?? false
        self.manageMessages = try container.decodeIfPresent(Bool.self, forKey: .manageMessages) ?? false
        self.createInvite = try container.decodeIfPresent(Bool.self, forKey: .createInvite) ?? false
    }
}

public struct MumboChannel: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let parentID: String?
    public let name: String
    public let description: String
    public let position: Int
    public let maxUsers: Int
    public let temporary: Bool?
    public let hasPassword: Bool?
    public let audioProfile: ChannelAudioProfile?
    public let roomName: String
    public let allowScreenShare: Bool?
    public let allowVideo: Bool?
    public let e2eeEnabled: Bool?
    public let e2eeMode: E2EEMode?
    public let createdAt: String
    public let myPermissions: EffectivePermissions?
    public let unreadCount: Int?
    public let lastReadMessageID: String?
    public let voiceNodeID: String?
    public let streamNodeID: String?

    public var normalizedVoiceNodeID: String? {
        guard let trimmed = voiceNodeID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public var normalizedStreamNodeID: String? {
        guard let trimmed = streamNodeID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public var isTemporary: Bool {
        temporary ?? false
    }

    public var isPasswordProtected: Bool {
        hasPassword ?? false
    }

    public var lockState: MumboChannelLockState {
        if myPermissions?.enter == false {
            return .restricted
        }
        if isPasswordProtected {
            return .passwordProtected
        }
        return .open
    }

    /// Whether the caller is allowed to enter this channel based on evaluated ACL permissions.
    public var isEnterable: Bool {
        lockState != .restricted
    }

    /// Pure sidebar display classification derived from ACL `lockState` and whether the node has children.
    public func presentationKind(hasChildren: Bool) -> MumboChannelPresentationKind {
        switch lockState {
        case .restricted:
            return hasChildren ? .categoryFolder : .restrictedChannel
        case .passwordProtected:
            return .passwordChannel
        case .open:
            return .channel
        }
    }

    public var effectiveAudioProfile: ChannelAudioProfile {
        audioProfile ?? .voice
    }

    public var isScreenShareAllowed: Bool {
        allowScreenShare ?? false
    }

    public var isVideoAllowed: Bool {
        allowVideo ?? false
    }

    public var mediaACL: ChannelMediaACL {
        ChannelMediaACL(
            allowScreenShare: isScreenShareAllowed,
            allowVideo: isVideoAllowed
        )
    }

    public var isE2EEEnabled: Bool {
        e2eeEnabled ?? false
    }

    public var effectiveE2EEMode: E2EEMode {
        isE2EEEnabled ? (e2eeMode ?? .sframeSharedKey) : .none
    }

    enum CodingKeys: String, CodingKey {
        case id
        case parentID = "parent_id"
        case name
        case description
        case position
        case maxUsers = "max_users"
        case temporary
        case hasPassword = "has_password"
        case audioProfile = "audio_profile"
        case roomName = "room_name"
        case allowScreenShare = "allow_screen_share"
        case allowVideo = "allow_video"
        case e2eeEnabled = "e2ee_enabled"
        case e2eeMode = "e2ee_mode"
        case createdAt = "created_at"
        case myPermissions = "my_permissions"
        case unreadCount = "unread_count"
        case lastReadMessageID = "last_read_message_id"
        case voiceNodeID = "voice_node_id"
        case streamNodeID = "stream_node_id"
    }

    public init(
        id: String,
        parentID: String?,
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        temporary: Bool? = nil,
        hasPassword: Bool? = nil,
        audioProfile: ChannelAudioProfile? = nil,
        roomName: String,
        allowScreenShare: Bool? = nil,
        allowVideo: Bool? = nil,
        e2eeEnabled: Bool? = nil,
        e2eeMode: E2EEMode? = nil,
        createdAt: String,
        myPermissions: EffectivePermissions? = nil,
        unreadCount: Int? = nil,
        lastReadMessageID: String? = nil,
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.description = description
        self.position = position
        self.maxUsers = maxUsers
        self.temporary = temporary
        self.hasPassword = hasPassword
        self.audioProfile = audioProfile
        self.roomName = roomName
        self.allowScreenShare = allowScreenShare
        self.allowVideo = allowVideo
        self.e2eeEnabled = e2eeEnabled
        self.e2eeMode = e2eeMode
        self.createdAt = createdAt
        self.myPermissions = myPermissions
        self.unreadCount = unreadCount
        self.lastReadMessageID = lastReadMessageID
        self.voiceNodeID = voiceNodeID
        self.streamNodeID = streamNodeID
    }
}

public struct ChannelsResponse: Codable, Equatable, Sendable {
    public let channels: [MumboChannel]

    public init(channels: [MumboChannel]) {
        self.channels = channels
    }
}

public struct CreateChannelRequest: Codable, Equatable, Sendable {
    public let parentID: String
    public let name: String
    public let description: String
    public let position: Int
    public let maxUsers: Int
    public let temporary: Bool?
    public let password: String?
    public let audioProfile: ChannelAudioProfile?
    public let e2eeEnabled: Bool?
    public let e2eeMode: E2EEMode?
    public let voiceNodeID: String?
    public let streamNodeID: String?

    enum CodingKeys: String, CodingKey {
        case parentID = "parent_id"
        case name
        case description
        case position
        case maxUsers = "max_users"
        case temporary
        case password
        case audioProfile = "audio_profile"
        case e2eeEnabled = "e2ee_enabled"
        case e2eeMode = "e2ee_mode"
        case voiceNodeID = "voice_node_id"
        case streamNodeID = "stream_node_id"
    }

    public init(
        parentID: String = "root",
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        temporary: Bool? = nil,
        password: String? = nil,
        audioProfile: ChannelAudioProfile? = nil,
        e2eeEnabled: Bool? = nil,
        e2eeMode: E2EEMode? = nil,
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil
    ) {
        self.parentID = parentID
        self.name = name
        self.description = description
        self.position = position
        self.maxUsers = maxUsers
        self.temporary = temporary
        self.password = password
        self.audioProfile = audioProfile
        self.e2eeEnabled = e2eeEnabled
        self.e2eeMode = e2eeMode
        let trimmedVoice = voiceNodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceNodeID = (trimmedVoice?.isEmpty == false) ? trimmedVoice : nil
        let trimmedStream = streamNodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.streamNodeID = (trimmedStream?.isEmpty == false) ? trimmedStream : nil
    }
}

public struct UpdateChannelRequest: Codable, Equatable, Sendable {
    public let parentID: String?
    public let name: String?
    public let description: String?
    public let position: Int?
    public let maxUsers: Int?
    public let temporary: Bool?
    public let password: String?
    public let clearPassword: Bool?
    public let audioProfile: ChannelAudioProfile?
    public let allowScreenShare: Bool?
    public let allowVideo: Bool?
    public let e2eeEnabled: Bool?
    public let voiceNodeID: String?
    public let streamNodeID: String?

    enum CodingKeys: String, CodingKey {
        case parentID = "parent_id"
        case name
        case description
        case position
        case maxUsers = "max_users"
        case temporary
        case password
        case clearPassword = "clear_password"
        case audioProfile = "audio_profile"
        case allowScreenShare = "allow_screen_share"
        case allowVideo = "allow_video"
        case e2eeEnabled = "e2ee_enabled"
        case voiceNodeID = "voice_node_id"
        case streamNodeID = "stream_node_id"
    }

    public var isEmpty: Bool {
        parentID == nil
            && name == nil
            && description == nil
            && position == nil
            && maxUsers == nil
            && temporary == nil
            && password == nil
            && clearPassword == nil
            && audioProfile == nil
            && allowScreenShare == nil
            && allowVideo == nil
            && e2eeEnabled == nil
            && voiceNodeID == nil
            && streamNodeID == nil
    }

    public init(
        parentID: String? = nil,
        name: String? = nil,
        description: String? = nil,
        position: Int? = nil,
        maxUsers: Int? = nil,
        temporary: Bool? = nil,
        password: String? = nil,
        clearPassword: Bool? = nil,
        audioProfile: ChannelAudioProfile? = nil,
        allowScreenShare: Bool? = nil,
        allowVideo: Bool? = nil,
        e2eeEnabled: Bool? = nil,
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil
    ) {
        self.parentID = parentID
        self.name = name
        self.description = description
        self.position = position
        self.maxUsers = maxUsers
        self.temporary = temporary
        self.password = password
        self.clearPassword = clearPassword
        self.audioProfile = audioProfile
        self.allowScreenShare = allowScreenShare
        self.allowVideo = allowVideo
        self.e2eeEnabled = e2eeEnabled
        self.voiceNodeID = voiceNodeID
        self.streamNodeID = streamNodeID
    }

    /// Builds a diff-only `UpdateChannelRequest` containing strictly modified fields.
    /// Protects `rootChannelID` from rename/reparent and rejects self/descendant reparenting.
    /// Pass `voiceNodeID` / `streamNodeID` as `.some("")` (or `.some(nil)`) to reset a binding to default;
    /// leave them outer-`nil` to omit node bindings from the diff.
    public static func diff(
        original: MumboChannel,
        allChannels: [MumboChannel],
        rootChannelID: String = "root",
        name: String,
        description: String,
        position: Int,
        maxUsers: Int,
        parentID: String?,
        temporary: Bool,
        passwordAction: MumboChannelPasswordAction,
        voiceNodeID: String?? = nil,
        streamNodeID: String?? = nil
    ) throws -> UpdateChannelRequest {
        let isRoot = (original.id == rootChannelID)

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw MumboChannelEditValidationError.emptyName
        }

        let nextName: String?
        if trimmedName != original.name {
            if isRoot {
                throw MumboChannelEditValidationError.rootCannotBeRenamed
            }
            nextName = trimmedName
        } else {
            nextName = nil
        }

        let nextParentID: String?
        if let parentID, parentID != original.parentID {
            if isRoot {
                throw MumboChannelEditValidationError.rootCannotBeMoved
            }
            if parentID == original.id {
                throw MumboChannelEditValidationError.cycleDetected
            }
            let descendants = MumboChannelNode.descendantIDs(of: original.id, in: allChannels)
            if descendants.contains(parentID) {
                throw MumboChannelEditValidationError.cycleDetected
            }
            nextParentID = parentID
        } else {
            nextParentID = nil
        }

        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextDescription: String? = (trimmedDescription != original.description) ? trimmedDescription : nil

        let clampedPosition = max(0, position)
        let nextPosition: Int? = (clampedPosition != original.position) ? clampedPosition : nil

        let clampedMaxUsers = max(0, maxUsers)
        let nextMaxUsers: Int? = (clampedMaxUsers != original.maxUsers) ? clampedMaxUsers : nil

        let nextTemporary: Bool? = (temporary != original.isTemporary) ? temporary : nil

        let nextPassword: String?
        let nextClearPassword: Bool?
        switch passwordAction {
        case .keep:
            nextPassword = nil
            nextClearPassword = nil
        case let .set(value):
            if value.isEmpty {
                nextPassword = nil
                nextClearPassword = nil
            } else {
                nextPassword = value
                nextClearPassword = nil
            }
        case .clear:
            if original.isPasswordProtected {
                nextPassword = nil
                nextClearPassword = true
            } else {
                nextPassword = nil
                nextClearPassword = nil
            }
        }

        let nextVoiceNodeID: String? = {
            guard let voiceNodeID else { return nil }
            let desired = (voiceNodeID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let current = original.normalizedVoiceNodeID ?? ""
            return desired != current ? desired : nil
        }()

        let nextStreamNodeID: String? = {
            guard let streamNodeID else { return nil }
            let desired = (streamNodeID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let current = original.normalizedStreamNodeID ?? ""
            return desired != current ? desired : nil
        }()

        return UpdateChannelRequest(
            parentID: nextParentID,
            name: nextName,
            description: nextDescription,
            position: nextPosition,
            maxUsers: nextMaxUsers,
            temporary: nextTemporary,
            password: nextPassword,
            clearPassword: nextClearPassword,
            voiceNodeID: nextVoiceNodeID,
            streamNodeID: nextStreamNodeID
        )
    }
}

public struct JoinTokenRequest: Codable, Equatable, Sendable {
    public let identity: String
    public let displayName: String
    public let metadata: String
    public let password: String?
    public let passphrase: String?
    public let attributes: [String: String]?
    public let preferredAudioMixMode: MumboDownlinkAudioMode?

    enum CodingKeys: String, CodingKey {
        case identity
        case displayName = "display_name"
        case metadata
        case password
        case passphrase
        case attributes
        case preferredAudioMixMode = "preferred_audio_mix_mode"
    }

    public init(
        identity: String,
        displayName: String = "",
        metadata: String = "",
        password: String? = nil,
        passphrase: String? = nil,
        attributes: [String: String]? = nil,
        preferredAudioMixMode: MumboDownlinkAudioMode? = nil
    ) {
        self.identity = identity
        self.displayName = displayName
        self.metadata = metadata
        self.password = password
        self.passphrase = passphrase
        self.attributes = attributes
        self.preferredAudioMixMode = preferredAudioMixMode
    }
}

// MARK: - Hybrid Auth & Invite DTOs (aligned with protocol/openapi.yaml)

public enum AuthIdentityProvider: String, Codable, Equatable, Hashable, Sendable {
    case guest
    case passphrase
    case invite
    case local
    case oidc
    case passkey
}

public struct AuthExternalIdentity: Codable, Equatable, Hashable, Sendable {
    public let provider: AuthIdentityProvider
    public let issuer: String?
    public let subject: String
    public let verifiedAt: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case issuer
        case subject
        case verifiedAt = "verified_at"
    }

    public init(
        provider: AuthIdentityProvider,
        issuer: String? = nil,
        subject: String,
        verifiedAt: String? = nil
    ) {
        self.provider = provider
        self.issuer = issuer
        self.subject = subject
        self.verifiedAt = verifiedAt
    }
}

public struct AuthUser: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String { userID }
    public let userID: String
    public let displayName: String
    public let username: String?
    public let provider: AuthIdentityProvider
    public let externalIdentities: [AuthExternalIdentity]?
    public let createdAt: String
    public let updatedAt: String
    public let lastSeenAt: String

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
        case username
        case provider
        case externalIdentities = "external_identities"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastSeenAt = "last_seen_at"
    }

    public init(
        userID: String,
        displayName: String,
        username: String? = nil,
        provider: AuthIdentityProvider,
        externalIdentities: [AuthExternalIdentity]? = nil,
        createdAt: String,
        updatedAt: String,
        lastSeenAt: String
    ) {
        self.userID = userID
        self.displayName = displayName
        self.username = username
        self.provider = provider
        self.externalIdentities = externalIdentities
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastSeenAt = lastSeenAt
    }
}

public enum MumboAccountAuthMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case localLogin = "local_login"
    case localRegister = "local_register"
    case invite = "invite"
    case passphrase = "passphrase"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .localLogin: return "Sign In"
        case .localRegister: return "Create Account"
        case .invite: return "Invite Code"
        case .passphrase: return "Passphrase"
        }
    }
}

/// Client-side input validation matching `server/internal/auth/service.go` (`validateUsername` and password rules).
public enum MumboAccountAuthValidation {
    public static let minUsernameLength = 3
    public static let maxUsernameLength = 64
    public static let minPasswordLength = 8
    public static let maxPasswordLength = 128

    public static func normalizedUsername(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func validateUsername(_ raw: String) -> String? {
        let normalized = normalizedUsername(raw)
        guard normalized.count >= minUsernameLength else {
            return "Username must be at least 3 characters."
        }
        guard normalized.count <= maxUsernameLength else {
            return "Username must be 64 characters or fewer."
        }
        for scalar in normalized.unicodeScalars {
            let value = scalar.value
            let isLowerAlpha = value >= 0x61 && value <= 0x7A
            let isDigit = value >= 0x30 && value <= 0x39
            let isAllowedPunct = value == 0x5F || value == 0x2D || value == 0x2E // '_', '-', '.'
            guard isLowerAlpha || isDigit || isAllowedPunct else {
                return "Username may only contain letters, numbers, '_', '-', and '.'."
            }
        }
        return nil
    }

    public static func validateRegistrationPassword(_ raw: String) -> String? {
        guard raw.count >= minPasswordLength else {
            return "Password must be at least 8 characters."
        }
        guard raw.count <= maxPasswordLength else {
            return "Password must be 128 characters or fewer."
        }
        return nil
    }
}

/// Static, privacy-safe copy and error mappers for Account Auth, Guest DM rejection, and Operator Token gating.
/// Never echoes submitted passwords, passphrases, invite codes, bearer tokens, peer IDs, or message bodies.
public enum MumboAccountAuthCopy {
    public static let directMessagesRequireAccount = "Direct messages require a signed-in account."
    public static let directMessageFailureReasonSignInRequired = "Sign in required"
    public static let adminAPIUnavailableMessage = "Admin API is not mounted on the main client listener. Enable MUMBO_ADMIN_ENABLED=true and set MUMBO_ADMIN_LISTEN_ADDR=\"\" on the server to use Operator Token moderation here. Operator Tokens are separate from normal user account passwords."
    public static let adminAPINotFoundMessage = "Admin API endpoint was not found (HTTP 404). It may be disabled or bound to a dedicated loopback listener (MUMBO_ADMIN_LISTEN_ADDR)."

    public static func isDirectMessageAccountRequiredError(_ error: Error) -> Bool {
        if case let MumboAPIError.httpError(statusCode, code, _) = error {
            return statusCode == 403 && code == "account_required"
        }
        return false
    }

    public static func isAdminAPINotFoundError(_ error: Error) -> Bool {
        if case let MumboAPIError.httpError(statusCode, _, _) = error {
            return statusCode == 404
        }
        return false
    }
}

/// Maps `POST /api/v1/auth/session` and auth errors to localized, secret-free user-facing message keys.
public enum MumboAccountAuthErrorMapper {
    public static func userMessage(for error: Error) -> String {
        guard case let MumboAPIError.httpError(statusCode, code, _) = error else {
            return "Unable to reach the server. Please check your connection and try again."
        }
        switch code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "invalid_credentials":
            return "Invalid username or password."
        case "username_taken":
            return "That username is already taken."
        case "invalid_invite":
            return "The invite code is invalid."
        case "invite_required":
            return "An invite code is required for this server."
        case "invite_expired":
            return "This invite code has expired."
        case "invite_revoked":
            return "This invite code has been revoked."
        case "invite_exhausted":
            return "This invite code has reached its usage limit."
        case "local_accounts_disabled":
            return "Local accounts are disabled on this server."
        case "passphrase_required":
            return "A server passphrase is required."
        case "invalid_passphrase":
            return "The server passphrase is incorrect."
        case "invalid_request", "invalid_input":
            return "Please check your details and try again."
        case "rate_limited":
            return "Too many attempts. Please wait and try again."
        case "auth_unavailable":
            return "Authentication is temporarily unavailable on this server."
        case "federation_not_implemented":
            return "External sign-in is not supported on this server."
        case "unauthorized":
            return "Your session is not authorized. Please sign in again."
        default:
            return "Authentication failed (HTTP \(statusCode))."
        }
    }
}

public struct AuthSessionRequest: Codable, Equatable, Sendable {
    public let mode: String?
    public let displayName: String?
    public let passphrase: String?
    public let inviteCode: String?
    public let username: String?
    public let password: String?

    enum CodingKeys: String, CodingKey {
        case mode
        case displayName = "display_name"
        case passphrase
        case inviteCode = "invite_code"
        case username
        case password
    }

    public init(
        mode: String? = nil,
        displayName: String? = nil,
        passphrase: String? = nil,
        inviteCode: String? = nil,
        username: String? = nil,
        password: String? = nil
    ) {
        self.mode = mode
        self.displayName = displayName
        self.passphrase = passphrase
        self.inviteCode = inviteCode
        self.username = username
        self.password = password
    }
}

public struct AuthSessionResponse: Codable, Equatable, Sendable {
    public let user: AuthUser
    public let accessToken: String
    public let accessExpiresAt: String
    public let refreshToken: String
    public let refreshExpiresAt: String
    public let familyID: String
    public let authMethod: String

    enum CodingKeys: String, CodingKey {
        case user
        case accessToken = "access_token"
        case accessExpiresAt = "access_expires_at"
        case refreshToken = "refresh_token"
        case refreshExpiresAt = "refresh_expires_at"
        case familyID = "family_id"
        case authMethod = "auth_method"
    }

    public init(
        user: AuthUser,
        accessToken: String,
        accessExpiresAt: String,
        refreshToken: String,
        refreshExpiresAt: String,
        familyID: String,
        authMethod: String
    ) {
        self.user = user
        self.accessToken = accessToken
        self.accessExpiresAt = accessExpiresAt
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
        self.familyID = familyID
        self.authMethod = authMethod
    }
}

public struct AuthRefreshRequest: Codable, Equatable, Sendable {
    public let refreshToken: String

    enum CodingKeys: String, CodingKey {
        case refreshToken = "refresh_token"
    }

    public init(refreshToken: String) {
        self.refreshToken = refreshToken
    }
}

public struct AuthLogoutRequest: Codable, Equatable, Sendable {
    public let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case refreshToken = "refresh_token"
    }

    public init(refreshToken: String? = nil) {
        self.refreshToken = refreshToken
    }
}

public struct AuthMeResponse: Codable, Equatable, Sendable {
    public let user: AuthUser
    public let familyID: String
    public let accessExpiresAt: String
    public let authMethod: String

    enum CodingKeys: String, CodingKey {
        case user
        case familyID = "family_id"
        case accessExpiresAt = "access_expires_at"
        case authMethod = "auth_method"
    }

    public init(
        user: AuthUser,
        familyID: String,
        accessExpiresAt: String,
        authMethod: String
    ) {
        self.user = user
        self.familyID = familyID
        self.accessExpiresAt = accessExpiresAt
        self.authMethod = authMethod
    }
}

public struct AdminInvite: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String?
    public let note: String?
    public let maxUses: Int
    public let uses: Int
    public let createdBy: String?
    public let createdAt: String
    public let expiresAt: String?
    public let revokedAt: String?
    public let revokedBy: String?
    public let updatedAt: String
    public let version: Int64
    public let active: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case note
        case maxUses = "max_uses"
        case uses
        case createdBy = "created_by"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case revokedAt = "revoked_at"
        case revokedBy = "revoked_by"
        case updatedAt = "updated_at"
        case version
        case active
    }

    public init(
        id: String,
        label: String? = nil,
        note: String? = nil,
        maxUses: Int = 0,
        uses: Int = 0,
        createdBy: String? = nil,
        createdAt: String,
        expiresAt: String? = nil,
        revokedAt: String? = nil,
        revokedBy: String? = nil,
        updatedAt: String,
        version: Int64 = 1,
        active: Bool = true
    ) {
        self.id = id
        self.label = label
        self.note = note
        self.maxUses = maxUses
        self.uses = uses
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.revokedBy = revokedBy
        self.updatedAt = updatedAt
        self.version = version
        self.active = active
    }
}

public struct AdminInviteListResponse: Codable, Equatable, Sendable {
    public let invites: [AdminInvite]

    public init(invites: [AdminInvite]) {
        self.invites = invites
    }
}

public struct AdminCreateInviteRequest: Codable, Equatable, Sendable {
    public let label: String?
    public let note: String?
    public let maxUses: Int?
    public let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case label
        case note
        case maxUses = "max_uses"
        case expiresAt = "expires_at"
    }

    public init(
        label: String? = nil,
        note: String? = nil,
        maxUses: Int? = nil,
        expiresAt: String? = nil
    ) {
        self.label = label
        self.note = note
        self.maxUses = maxUses
        self.expiresAt = expiresAt
    }
}

public struct AdminCreateInviteResponse: Codable, Equatable, Sendable {
    public let invite: AdminInvite
    public let code: String

    public init(invite: AdminInvite, code: String) {
        self.invite = invite
        self.code = code
    }
}

public struct AdminUpdateInviteRequest: Codable, Equatable, Sendable {
    public let label: String?
    public let note: String?
    public let maxUses: Int?
    public let expiresAt: String?
    public let version: Int64?

    enum CodingKeys: String, CodingKey {
        case label
        case note
        case maxUses = "max_uses"
        case expiresAt = "expires_at"
        case version
    }

    public init(
        label: String? = nil,
        note: String? = nil,
        maxUses: Int? = nil,
        expiresAt: String? = nil,
        version: Int64? = nil
    ) {
        self.label = label
        self.note = note
        self.maxUses = maxUses
        self.expiresAt = expiresAt
        self.version = version
    }
}

public struct JoinTokenResponse: Codable, Equatable, Sendable {
    public let url: String
    public let token: String
    public let channelID: String
    public let roomName: String
    public let identity: String
    public let displayName: String
    public let audioProfile: ChannelAudioProfile?
    public let audioPreset: AudioProfilePreset?
    public let e2eeEnabled: Bool?
    public let e2eeMode: E2EEMode?
    public let voiceNodeID: String?
    public let voiceNodeRegion: String?
    public let streamNodeID: String?
    public let streamNodeRegion: String?
    public let streamSplit: Bool?
    public let liveRoomName: String?
    public let expiresAt: String
    public let serverTime: String?
    public let audioMix: MumboAudioMixInfo?

    public var effectiveAudioProfile: ChannelAudioProfile {
        audioProfile ?? audioPreset?.profile ?? .voice
    }

    public var isE2EEEnabled: Bool {
        e2eeEnabled ?? false
    }

    public var effectiveE2EEMode: E2EEMode {
        isE2EEEnabled ? (e2eeMode ?? .sframeSharedKey) : .none
    }

    public var isStreamSplit: Bool {
        streamSplit ?? false
    }

    public var effectiveLiveRoomName: String? {
        guard isStreamSplit,
              let trimmed = liveRoomName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case url
        case token
        case channelID = "channel_id"
        case roomName = "room_name"
        case identity
        case displayName = "display_name"
        case audioProfile = "audio_profile"
        case audioPreset = "audio_preset"
        case e2eeEnabled = "e2ee_enabled"
        case e2eeMode = "e2ee_mode"
        case voiceNodeID = "voice_node_id"
        case voiceNodeRegion = "voice_node_region"
        case streamNodeID = "stream_node_id"
        case streamNodeRegion = "stream_node_region"
        case streamSplit = "stream_split"
        case liveRoomName = "live_room_name"
        case expiresAt = "expires_at"
        case serverTime = "server_time"
        case audioMix = "audio_mix"
    }

    public init(
        url: String,
        token: String,
        channelID: String,
        roomName: String,
        identity: String,
        displayName: String,
        audioProfile: ChannelAudioProfile? = nil,
        audioPreset: AudioProfilePreset? = nil,
        e2eeEnabled: Bool? = nil,
        e2eeMode: E2EEMode? = nil,
        voiceNodeID: String? = nil,
        voiceNodeRegion: String? = nil,
        streamNodeID: String? = nil,
        streamNodeRegion: String? = nil,
        streamSplit: Bool? = nil,
        liveRoomName: String? = nil,
        expiresAt: String,
        serverTime: String? = nil,
        audioMix: MumboAudioMixInfo? = nil
    ) {
        self.url = url
        self.token = token
        self.channelID = channelID
        self.roomName = roomName
        self.identity = identity
        self.displayName = displayName
        self.audioProfile = audioProfile
        self.audioPreset = audioPreset
        self.e2eeEnabled = e2eeEnabled
        self.e2eeMode = e2eeMode
        self.voiceNodeID = voiceNodeID
        self.voiceNodeRegion = voiceNodeRegion
        self.streamNodeID = streamNodeID
        self.streamNodeRegion = streamNodeRegion
        self.streamSplit = streamSplit
        self.liveRoomName = liveRoomName
        self.expiresAt = expiresAt
        self.serverTime = serverTime
        self.audioMix = audioMix
    }
}

public enum MumboPrioritySpeakerAttribute {
    public static let attributeKey = "priority_speaker"

    /// Parses a participant attribute string value for `priority_speaker`.
    /// Accepts `"true"`, `"1"`, or `"yes"` (case-insensitive, trimmed).
    public static func parse(_ rawValue: String?) -> Bool {
        guard let rawValue else { return false }
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes":
            return true
        default:
            return false
        }
    }
}

/// Canonical per-user local audio preference persisted under `(serverKey, identity)`.
public struct ParticipantAudioPreference: Codable, Equatable, Sendable {
    public static let volumeRange: ClosedRange<Double> = 0.0...3.0
    public static let defaultVolume: Double = 1.0
    public static let unitySnapTolerance: Double = 0.025
    public static let `default` = ParticipantAudioPreference()

    private static let defaultEpsilon: Double = 0.000_001

    public var volume: Double
    public var isLocallyMuted: Bool

    enum CodingKeys: String, CodingKey {
        case volume
        case isLocallyMuted = "is_locally_muted"
    }

    public init(
        volume: Double = defaultVolume,
        isLocallyMuted: Bool = false
    ) {
        self.volume = Self.clampVolume(volume)
        self.isLocallyMuted = isLocallyMuted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawVolume = (try? container.decodeIfPresent(Double.self, forKey: .volume)) ?? Self.defaultVolume
        self.volume = Self.clampVolume(rawVolume)
        self.isLocallyMuted = (try? container.decodeIfPresent(Bool.self, forKey: .isLocallyMuted)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.clampVolume(volume), forKey: .volume)
        try container.encode(isLocallyMuted, forKey: .isLocallyMuted)
    }

    /// Returns `true` when both volume and local mute match unmodified defaults.
    public var isDefault: Bool {
        abs(Self.clampVolume(volume) - Self.defaultVolume) <= Self.defaultEpsilon && !isLocallyMuted
    }

    /// Clamps a raw volume multiplier into `0.0...3.0` (`0%–300%`), safely handling `NaN` and `±inf`.
    public static func clampVolume(_ raw: Double) -> Double {
        if raw.isNaN {
            return defaultVolume
        }
        if raw <= volumeRange.lowerBound {
            return volumeRange.lowerBound
        }
        if raw >= volumeRange.upperBound {
            return volumeRange.upperBound
        }
        return raw
    }

    /// Clamps `raw` to `0.0...3.0` and snaps values within `1.0 ± tolerance` directly to `1.0`.
    public static func snapVolume(_ raw: Double, tolerance: Double = unitySnapTolerance) -> Double {
        let clamped = clampVolume(raw)
        let effectiveTolerance = (tolerance.isNaN || tolerance < 0) ? 0.0 : tolerance
        // Include a tiny epsilon so exact decimal boundaries (e.g. 0.975 / 1.025) snap under IEEE-754.
        if abs(clamped - defaultVolume) <= effectiveTolerance + 1e-12 {
            return defaultVolume
        }
        return clamped
    }

    /// Returns `true` when `raw` (after clamping) falls inside the unity snap zone (`1.0 ± tolerance`).
    public static func isSnappedToUnity(_ raw: Double, tolerance: Double = unitySnapTolerance) -> Bool {
        let clamped = clampVolume(raw)
        let effectiveTolerance = (tolerance.isNaN || tolerance < 0) ? 0.0 : tolerance
        return abs(clamped - defaultVolume) <= effectiveTolerance + 1e-12
    }

    /// Builds a canonical server key, preferring a non-empty `server_id` and otherwise
    /// falling back to `MumboServerURLNormalizer.canonicalKey` (`scheme://host:port/path`).
    /// Returns an empty string when `serverID` is absent and `baseURLString` cannot be normalized safely.
    public static func canonicalServerKey(serverID: String?, baseURLString: String) -> String {
        if let trimmedID = serverID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedID.isEmpty {
            return "server-id:\(trimmedID)"
        }
        if let canonicalURL = try? MumboServerURLNormalizer.canonicalKey(baseURLString) {
            return canonicalURL
        }
        return ""
    }
}

public struct PresenceParticipant: Codable, Identifiable, Equatable, Sendable {
    public var id: String { identity }
    public let identity: String
    public let displayName: String
    public let channelID: String
    public let roomName: String
    public let isMuted: Bool
    public let serverMuted: Bool?
    public let serverDeafened: Bool?
    public let metadata: String?
    public let attributes: [String: String]?
    public let hidden: Bool?
    public let agent: Bool?
    public let recorder: Bool?
    public let prioritySpeaker: Bool?
    public let joinedAt: String

    /// Effective server-side mute state (deafened always implies muted).
    public var isServerMuted: Bool {
        (serverMuted ?? false) || (serverDeafened ?? false)
    }

    /// Effective server-side deafen state.
    public var isServerDeafened: Bool {
        serverDeafened ?? false
    }

    /// Effective priority-speaker flag from explicit `priority_speaker` JSON field or participant attributes.
    public var isPrioritySpeaker: Bool {
        prioritySpeaker ?? MumboPrioritySpeakerAttribute.parse(attributes?[MumboPrioritySpeakerAttribute.attributeKey])
    }

    enum CodingKeys: String, CodingKey {
        case identity
        case displayName = "display_name"
        case channelID = "channel_id"
        case roomName = "room_name"
        case isMuted = "is_muted"
        case serverMuted = "server_muted"
        case serverDeafened = "server_deafened"
        case metadata
        case attributes
        case hidden
        case agent
        case recorder
        case prioritySpeaker = "priority_speaker"
        case joinedAt = "joined_at"
    }

    public init(
        identity: String,
        displayName: String,
        channelID: String,
        roomName: String,
        isMuted: Bool = false,
        serverMuted: Bool? = nil,
        serverDeafened: Bool? = nil,
        metadata: String? = nil,
        attributes: [String: String]? = nil,
        hidden: Bool? = nil,
        agent: Bool? = nil,
        recorder: Bool? = nil,
        prioritySpeaker: Bool? = nil,
        joinedAt: String
    ) {
        self.identity = identity
        self.displayName = displayName
        self.channelID = channelID
        self.roomName = roomName
        self.serverDeafened = serverDeafened
        self.serverMuted = (serverDeafened == true) ? true : serverMuted
        self.isMuted = isMuted || (serverMuted == true) || (serverDeafened == true)
        self.metadata = metadata
        self.attributes = attributes
        self.hidden = hidden
        self.agent = agent
        self.recorder = recorder
        self.prioritySpeaker = prioritySpeaker
        self.joinedAt = joinedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let identity = try container.decode(String.self, forKey: .identity)
        let displayName = try container.decode(String.self, forKey: .displayName)
        let channelID = try container.decode(String.self, forKey: .channelID)
        let roomName = try container.decode(String.self, forKey: .roomName)
        let isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        let serverMuted = try container.decodeIfPresent(Bool.self, forKey: .serverMuted)
        let serverDeafened = try container.decodeIfPresent(Bool.self, forKey: .serverDeafened)
        let metadata = try container.decodeIfPresent(String.self, forKey: .metadata)
        let attributes = try container.decodeIfPresent([String: String].self, forKey: .attributes)
        let hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden)
        let agent = try container.decodeIfPresent(Bool.self, forKey: .agent)
        let recorder = try container.decodeIfPresent(Bool.self, forKey: .recorder)
        let prioritySpeaker = try container.decodeIfPresent(Bool.self, forKey: .prioritySpeaker)
        let joinedAt = try container.decode(String.self, forKey: .joinedAt)
        self.init(
            identity: identity,
            displayName: displayName,
            channelID: channelID,
            roomName: roomName,
            isMuted: isMuted,
            serverMuted: serverMuted,
            serverDeafened: serverDeafened,
            metadata: metadata,
            attributes: attributes,
            hidden: hidden,
            agent: agent,
            recorder: recorder,
            prioritySpeaker: prioritySpeaker,
            joinedAt: joinedAt
        )
    }
}

public struct PresenceResponse: Codable, Equatable, Sendable {
    public let participants: [PresenceParticipant]

    public init(participants: [PresenceParticipant]) {
        self.participants = participants
    }
}

public enum MumboMessageScope: String, Codable, Equatable, Sendable {
    case channel
    case direct
    case tree
}

public enum MumboMessageFormat: String, Codable, Equatable, Sendable {
    case plain
    case markdown
}

/// Aggregated emoji reaction summary attached to message responses.
public struct MumboReactionSummary: Codable, Equatable, Hashable, Sendable {
    public let emoji: String
    public let count: Int
    public let reactedByMe: Bool

    enum CodingKeys: String, CodingKey {
        case emoji
        case count
        case reactedByMe = "reacted_by_me"
    }

    public init(emoji: String, count: Int, reactedByMe: Bool = false) {
        self.emoji = emoji
        self.count = max(0, count)
        self.reactedByMe = reactedByMe
    }
}

/// Pure helpers for quick reactions, optimistic toggling, and fail-closed DM reaction SSE filtering.
public enum MumboReactionPolicy {
    public static let quickEmojis: [String] = ["👍", "❤️", "😂", "🎉", "😮", "😢"]

    /// Applies an optimistic toggle for `emoji`, returning the updated reactions list
    /// and whether the toggle represents an addition (`true`) or removal (`false`).
    public static func applyOptimisticToggle(
        to reactions: [MumboReactionSummary],
        emoji: String
    ) -> (next: [MumboReactionSummary], isAdding: Bool) {
        var next = reactions
        if let idx = next.firstIndex(where: { $0.emoji == emoji }) {
            let current = next[idx]
            if current.reactedByMe {
                let updatedCount = current.count - 1
                if updatedCount <= 0 {
                    next.remove(at: idx)
                } else {
                    next[idx] = MumboReactionSummary(emoji: emoji, count: updatedCount, reactedByMe: false)
                }
                return (next, false)
            } else {
                next[idx] = MumboReactionSummary(emoji: emoji, count: current.count + 1, reactedByMe: true)
                return (next, true)
            }
        } else {
            next.append(MumboReactionSummary(emoji: emoji, count: 1, reactedByMe: true))
            return (next, true)
        }
    }

    /// Merges an incoming `message_reactions_updated` SSE event into an existing summary array.
    /// Preserves the viewer's `reactedByMe` flag when `actor != localIdentity`.
    public static func applyingServerEvent(
        to reactions: [MumboReactionSummary],
        emoji: String,
        count: Int,
        actor: String,
        action: String,
        localIdentity: String?
    ) -> [MumboReactionSummary] {
        var next = reactions
        let normalizedLocal = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isSelfActor = !normalizedLocal.isEmpty && actor.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedLocal

        if count <= 0 {
            next.removeAll { $0.emoji == emoji }
            return next
        }

        if let idx = next.firstIndex(where: { $0.emoji == emoji }) {
            let reactedByMe = isSelfActor ? (action == "added") : next[idx].reactedByMe
            next[idx] = MumboReactionSummary(emoji: emoji, count: count, reactedByMe: reactedByMe)
        } else {
            let reactedByMe = isSelfActor && (action == "added")
            next.append(MumboReactionSummary(emoji: emoji, count: count, reactedByMe: reactedByMe))
        }
        return next
    }

    /// Fail-closed check for `scope == "direct"` SSE `message_reactions_updated` events.
    /// On the server, `payload.peerIdentity` is computed relative to `payload.actor`, so
    /// the viewer's conversation peer is `peerIdentity` when `actor == localIdentity` and
    /// `actor` otherwise.
    public static func resolveAuthorizedDirectPeer(
        for payload: MumboMessageReactionsUpdatedPayload,
        localIdentity: String?
    ) -> String? {
        guard payload.scope == "direct",
              let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty else {
            return nil
        }
        let actor = payload.actor.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerField = payload.peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !actor.isEmpty, !peerField.isEmpty else { return nil }
        if actor == local {
            return peerField
        }
        if peerField == local {
            return actor
        }
        return nil
    }
}

public struct MumboMessage: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let seq: UInt64
    public let clientMsgID: String
    public let scope: MumboMessageScope
    public let channelID: String?
    public let senderIdentity: String
    public let senderDisplayName: String?
    public let recipientIdentity: String?
    public let body: String
    public let format: MumboMessageFormat
    public let replyToID: String?
    public let treeRootID: String?
    public let attachmentIDs: [String]?
    public let mentionIdentities: [String]?
    public let mentionAll: Bool?
    public let createdAt: String
    public let editedAt: String?
    public let deletedAt: String?
    public let reactions: [MumboReactionSummary]?

    enum CodingKeys: String, CodingKey {
        case id
        case seq
        case clientMsgID = "client_msg_id"
        case scope
        case channelID = "channel_id"
        case senderIdentity = "sender_identity"
        case senderDisplayName = "sender_display_name"
        case recipientIdentity = "recipient_identity"
        case body
        case format
        case replyToID = "reply_to_id"
        case treeRootID = "tree_root_id"
        case attachmentIDs = "attachment_ids"
        case mentionIdentities = "mention_identities"
        case mentionAll = "mention_all"
        case createdAt = "created_at"
        case editedAt = "edited_at"
        case deletedAt = "deleted_at"
        case reactions
    }

    public init(
        id: String,
        seq: UInt64,
        clientMsgID: String,
        scope: MumboMessageScope,
        channelID: String? = nil,
        senderIdentity: String,
        senderDisplayName: String? = nil,
        recipientIdentity: String? = nil,
        body: String,
        format: MumboMessageFormat = .plain,
        replyToID: String? = nil,
        treeRootID: String? = nil,
        attachmentIDs: [String]? = nil,
        mentionIdentities: [String]? = nil,
        mentionAll: Bool? = nil,
        createdAt: String,
        editedAt: String? = nil,
        deletedAt: String? = nil,
        reactions: [MumboReactionSummary]? = nil
    ) {
        self.id = id
        self.seq = seq
        self.clientMsgID = clientMsgID
        self.scope = scope
        self.channelID = channelID
        self.senderIdentity = senderIdentity
        self.senderDisplayName = senderDisplayName
        self.recipientIdentity = recipientIdentity
        self.body = body
        self.format = format
        self.replyToID = replyToID
        self.treeRootID = treeRootID
        self.attachmentIDs = attachmentIDs
        self.mentionIdentities = mentionIdentities
        self.mentionAll = mentionAll
        self.createdAt = createdAt
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.reactions = reactions
    }
}

/// Request payload for `PATCH` edit routes on channel and direct messages.
public struct UpdateMessageRequest: Codable, Equatable, Sendable {
    public let body: String
    public let format: MumboMessageFormat?
    public let mentionIdentities: [String]?
    public let mentionAll: Bool?

    enum CodingKeys: String, CodingKey {
        case body
        case format
        case mentionIdentities = "mention_identities"
        case mentionAll = "mention_all"
    }

    public init(
        body: String,
        format: MumboMessageFormat? = nil,
        mentionIdentities: [String]? = nil,
        mentionAll: Bool? = nil
    ) {
        self.body = body
        self.format = format
        self.mentionIdentities = mentionIdentities
        self.mentionAll = mentionAll
    }
}

/// Response payload from `DELETE` message tombstone routes.
public struct MessageDeleteResponse: Codable, Equatable, Sendable {
    public let message: MumboMessage
    public let deleted: Bool
    public let alreadyDeleted: Bool

    enum CodingKeys: String, CodingKey {
        case message
        case deleted
        case alreadyDeleted = "already_deleted"
    }

    public init(message: MumboMessage, deleted: Bool, alreadyDeleted: Bool) {
        self.message = message
        self.deleted = deleted
        self.alreadyDeleted = alreadyDeleted
    }
}

/// Response payload from `PUT` / `DELETE` message reaction endpoints.
public struct MessageReactionResponse: Codable, Equatable, Sendable {
    public let messageID: String
    public let scope: MumboMessageScope
    public let channelID: String?
    public let emoji: String
    public let count: Int
    public let action: String
    public let changed: Bool
    public let reactions: [MumboReactionSummary]

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case scope
        case channelID = "channel_id"
        case emoji
        case count
        case action
        case changed
        case reactions
    }

    public init(
        messageID: String,
        scope: MumboMessageScope,
        channelID: String? = nil,
        emoji: String,
        count: Int,
        action: String,
        changed: Bool,
        reactions: [MumboReactionSummary]
    ) {
        self.messageID = messageID
        self.scope = scope
        self.channelID = channelID
        self.emoji = emoji
        self.count = count
        self.action = action
        self.changed = changed
        self.reactions = reactions
    }
}

/// Real-time SSE payload for `message_reactions_updated` events.
/// Intentionally omits `reacted_by_me`, which differs per viewer.
public struct MumboMessageReactionsUpdatedPayload: Codable, Equatable, Sendable {
    public let messageID: String
    public let scope: String
    public let channelID: String?
    public let peerIdentity: String?
    public let emoji: String
    public let count: Int
    public let actor: String
    public let action: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case scope
        case channelID = "channel_id"
        case peerIdentity = "peer_identity"
        case emoji
        case count
        case actor
        case action
        case updatedAt = "updated_at"
    }

    public init(
        messageID: String,
        scope: String,
        channelID: String? = nil,
        peerIdentity: String? = nil,
        emoji: String,
        count: Int,
        actor: String,
        action: String,
        updatedAt: String
    ) {
        self.messageID = messageID
        self.scope = scope
        self.channelID = channelID
        self.peerIdentity = peerIdentity
        self.emoji = emoji
        self.count = count
        self.actor = actor
        self.action = action
        self.updatedAt = updatedAt
    }
}

public struct CreateMessageRequest: Codable, Equatable, Sendable {
    public let clientMsgID: String
    public let senderIdentity: String?
    public let senderDisplayName: String?
    public let body: String
    public let format: MumboMessageFormat
    public let replyToID: String?
    public let attachmentIDs: [String]?
    public let mentionIdentities: [String]?
    public let mentionAll: Bool?

    enum CodingKeys: String, CodingKey {
        case clientMsgID = "client_msg_id"
        case senderIdentity = "sender_identity"
        case senderDisplayName = "sender_display_name"
        case body
        case format
        case replyToID = "reply_to_id"
        case attachmentIDs = "attachment_ids"
        case mentionIdentities = "mention_identities"
        case mentionAll = "mention_all"
    }

    public init(
        clientMsgID: String = UUID().uuidString.lowercased(),
        senderIdentity: String? = nil,
        senderDisplayName: String? = nil,
        body: String,
        format: MumboMessageFormat = .plain,
        replyToID: String? = nil,
        attachmentIDs: [String]? = nil,
        mentionIdentities: [String]? = nil,
        mentionAll: Bool? = nil
    ) {
        self.clientMsgID = clientMsgID
        self.senderIdentity = senderIdentity
        self.senderDisplayName = senderDisplayName
        self.body = body
        self.format = format
        self.replyToID = replyToID
        self.attachmentIDs = attachmentIDs
        self.mentionIdentities = mentionIdentities
        self.mentionAll = mentionAll
    }
}

// MARK: - Image Attachments (#315)

public enum MumboAttachmentVariant: String, Codable, Equatable, Sendable {
    case original
    case thumb
    case liveVideo = "live_video"
}

public enum MumboAttachmentUploadLimits {
    public static let maxUploadBytes: Int = 10 * 1024 * 1024 // 10 MiB
    public static let maxLiveVideoBytes: Int = 15 * 1024 * 1024 // 15 MiB
    public static let maxLiveVideoDurationMs: Int = 6_000
    public static let maxImageDimension: Int = 2048
    public static let defaultJPEGQuality: Double = 0.82
    public static let maxAttachmentsPerMessage: Int = 10
    public static let allowedMIMETypes: Set<String> = [
        "image/jpeg",
        "image/png",
        "image/gif",
        "image/webp"
    ]
    public static let allowedLiveVideoMIMETypes: Set<String> = [
        "video/quicktime",
        "video/mp4"
    ]
}

public struct MumboAttachment: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let mimeType: String
    public let width: Int
    public let height: Int
    public let sizeBytes: Int64
    public let url: String
    public let thumbURL: String
    public let encrypted: Bool?
    public let isHDR: Bool?
    public let hdrFormat: String?
    public let mediaKind: String?
    public let liveVideoMIMEType: String?
    public let liveVideoSizeBytes: Int64?
    public let liveVideoETag: String?
    public let liveVideoDurationMs: Int?
    public let liveVideoURL: String?
    public let createdAt: String
    public let expiresAt: String?

    public var isEncryptedBlob: Bool {
        encrypted == true
    }

    public var isHDREnabled: Bool {
        isHDR == true
    }

    public var isLivePhoto: Bool {
        mediaKind == "live_photo" || liveVideoURL != nil || liveVideoMIMEType != nil
    }

    enum CodingKeys: String, CodingKey {
        case id
        case mimeType = "mime_type"
        case width
        case height
        case sizeBytes = "size_bytes"
        case url
        case thumbURL = "thumb_url"
        case encrypted
        case isHDR = "is_hdr"
        case hdrFormat = "hdr_format"
        case mediaKind = "media_kind"
        case liveVideoMIMEType = "live_video_mime_type"
        case liveVideoSizeBytes = "live_video_size_bytes"
        case liveVideoETag = "live_video_etag"
        case liveVideoDurationMs = "live_video_duration_ms"
        case liveVideoURL = "live_video_url"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }

    public init(
        id: String,
        mimeType: String,
        width: Int,
        height: Int,
        sizeBytes: Int64,
        url: String,
        thumbURL: String,
        createdAt: String,
        expiresAt: String? = nil,
        encrypted: Bool? = nil,
        isHDR: Bool? = nil,
        hdrFormat: String? = nil,
        mediaKind: String? = nil,
        liveVideoMIMEType: String? = nil,
        liveVideoSizeBytes: Int64? = nil,
        liveVideoETag: String? = nil,
        liveVideoDurationMs: Int? = nil,
        liveVideoURL: String? = nil
    ) {
        self.id = id
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.sizeBytes = sizeBytes
        self.url = url
        self.thumbURL = thumbURL
        self.encrypted = encrypted
        self.isHDR = isHDR
        self.hdrFormat = hdrFormat
        self.mediaKind = mediaKind
        self.liveVideoMIMEType = liveVideoMIMEType
        self.liveVideoSizeBytes = liveVideoSizeBytes
        self.liveVideoETag = liveVideoETag
        self.liveVideoDurationMs = liveVideoDurationMs
        self.liveVideoURL = liveVideoURL
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public enum MumboAttachmentDownloadResult: Equatable, Sendable {
    case data(Data, mimeType: String, eTag: String?)
    case notModified
}

/// Bounded in-memory attachment cache plus temporary gallery preview file manager.
/// Never stores bearer tokens on disk or in cache keys.
public final class MumboAttachmentCache: @unchecked Sendable {
    private struct Entry {
        let data: Data
        let mimeType: String
        let eTag: String?
        var lastAccess: UInt64
    }

    private let lock = NSLock()
    private let maxTotalBytes: Int
    private var totalBytes: Int = 0
    private var accessCounter: UInt64 = 0
    private var entries: [String: Entry] = [:]
    private var temporaryPreviewURLs: Set<URL> = []
    private let tempDirectory: URL

    public init(
        maxTotalBytes: Int = 32 * 1024 * 1024,
        tempDirectory: URL? = nil
    ) {
        self.maxTotalBytes = max(1024 * 1024, maxTotalBytes)
        self.tempDirectory = tempDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-attachment-previews", isDirectory: true)
    }

    public static func cacheKey(
        id: String,
        variant: MumboAttachmentVariant,
        serverKey: String = "",
        identity: String = ""
    ) -> String {
        "\(serverKey)|\(identity)|\(id)|\(variant.rawValue)"
    }

    public func get(
        id: String,
        variant: MumboAttachmentVariant,
        serverKey: String = "",
        identity: String = ""
    ) -> (data: Data, mimeType: String, eTag: String?)? {
        let key = Self.cacheKey(id: id, variant: variant, serverKey: serverKey, identity: identity)
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        accessCounter &+= 1
        entry.lastAccess = accessCounter
        entries[key] = entry
        return (entry.data, entry.mimeType, entry.eTag)
    }

    public func set(
        id: String,
        variant: MumboAttachmentVariant,
        data: Data,
        mimeType: String,
        eTag: String? = nil,
        serverKey: String = "",
        identity: String = ""
    ) {
        guard data.count <= maxTotalBytes else { return }
        let key = Self.cacheKey(id: id, variant: variant, serverKey: serverKey, identity: identity)
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.data.count
        }
        while totalBytes + data.count > maxTotalBytes,
              let lruKey = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key,
              let removed = entries.removeValue(forKey: lruKey) {
            totalBytes -= removed.data.count
        }
        accessCounter &+= 1
        entries[key] = Entry(data: data, mimeType: mimeType, eTag: eTag, lastAccess: accessCounter)
        totalBytes += data.count
    }

    public func remove(
        id: String,
        variant: MumboAttachmentVariant,
        serverKey: String = "",
        identity: String = ""
    ) {
        let key = Self.cacheKey(id: id, variant: variant, serverKey: serverKey, identity: identity)
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.data.count
        }
    }

    /// Removes all cached variants (`original`, `thumb`, `liveVideo`) for an attachment ID
    /// (for example after receiving HTTP `410 Gone`).
    public func removeAllVariants(
        id: String,
        serverKey: String = "",
        identity: String = ""
    ) {
        let variants: [MumboAttachmentVariant] = [.original, .thumb, .liveVideo]
        lock.lock()
        defer { lock.unlock() }
        for variant in variants {
            let key = Self.cacheKey(id: id, variant: variant, serverKey: serverKey, identity: identity)
            if let existing = entries.removeValue(forKey: key) {
                totalBytes -= existing.data.count
            }
        }
    }

    public func cachedByteCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    public func cachedTemporaryPreviewCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return temporaryPreviewURLs.count
    }

    /// Writes a temporary preview file for full-screen gallery / QuickLook viewing
    /// and registers it so `cleanupTemporaryPreviews()` removes it on close.
    @discardableResult
    public func createTemporaryPreviewFile(id: String, data: Data, fileExtension: String = "jpg") throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let safeID = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        let safeExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty
            ? "bin"
            : fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let url = tempDirectory.appendingPathComponent("\(safeID)-\(UUID().uuidString.lowercased()).\(safeExt)")
        try data.write(to: url, options: .atomic)
        lock.lock()
        temporaryPreviewURLs.insert(url)
        lock.unlock()
        return url
    }

    /// Removes all temporary gallery preview files tracked by this cache instance.
    public func cleanupTemporaryPreviews() {
        lock.lock()
        let urls = temporaryPreviewURLs
        temporaryPreviewURLs.removeAll()
        lock.unlock()
        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
        if let contents = try? fm.contentsOfDirectory(at: tempDirectory, includingPropertiesForKeys: nil),
           contents.isEmpty {
            try? fm.removeItem(at: tempDirectory)
        }
    }

    public func clearAll() {
        lock.lock()
        entries.removeAll()
        totalBytes = 0
        lock.unlock()
        cleanupTemporaryPreviews()
    }
}

public struct MessageMutationResponse: Codable, Equatable, Sendable {
    public let message: MumboMessage
    public let deduplicated: Bool

    public init(message: MumboMessage, deduplicated: Bool) {
        self.message = message
        self.deduplicated = deduplicated
    }
}

public struct TreeBroadcastResponse: Codable, Equatable, Sendable {
    public let rootChannelID: String
    public let channelIDs: [String]
    public let messages: [MumboMessage]
    public let count: Int
    public let deduplicated: Bool

    enum CodingKeys: String, CodingKey {
        case rootChannelID = "root_channel_id"
        case channelIDs = "channel_ids"
        case messages
        case count
        case deduplicated
    }

    public init(
        rootChannelID: String,
        channelIDs: [String],
        messages: [MumboMessage],
        count: Int,
        deduplicated: Bool
    ) {
        self.rootChannelID = rootChannelID
        self.channelIDs = channelIDs
        self.messages = messages
        self.count = count
        self.deduplicated = deduplicated
    }
}

public struct MumboReadCursor: Codable, Equatable, Sendable {
    public let identity: String
    public let channelID: String
    public let lastReadMessageID: String
    public let lastReadSeq: UInt64?
    public let unreadCount: Int
    public let updatedAt: String
    public let displayName: String?
    public let hasAvatar: Bool?
    public let avatarETag: String?

    enum CodingKeys: String, CodingKey {
        case identity
        case channelID = "channel_id"
        case lastReadMessageID = "last_read_message_id"
        case lastReadSeq = "last_read_seq"
        case unreadCount = "unread_count"
        case updatedAt = "updated_at"
        case displayName = "display_name"
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
    }

    public init(
        identity: String,
        channelID: String,
        lastReadMessageID: String,
        lastReadSeq: UInt64? = nil,
        unreadCount: Int,
        updatedAt: String,
        displayName: String? = nil,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil
    ) {
        self.identity = identity
        self.channelID = channelID
        self.lastReadMessageID = lastReadMessageID
        self.lastReadSeq = lastReadSeq
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }
}

public struct MumboChannelReadCursorsResponse: Codable, Equatable, Sendable {
    public let channelID: String
    public let readCursors: [MumboReadCursor]
    public let totalReaders: Int

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case readCursors = "read_cursors"
        case totalReaders = "total_readers"
    }

    public init(
        channelID: String,
        readCursors: [MumboReadCursor],
        totalReaders: Int
    ) {
        self.channelID = channelID
        self.readCursors = readCursors
        self.totalReaders = totalReaders
    }
}

public struct MumboDirectReadCursor: Codable, Equatable, Sendable {
    public let identity: String
    public let peerIdentity: String
    public let lastReadMessageID: String
    public let lastReadSeq: UInt64?
    public let unreadCount: Int
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case identity
        case peerIdentity = "peer_identity"
        case lastReadMessageID = "last_read_message_id"
        case lastReadSeq = "last_read_seq"
        case unreadCount = "unread_count"
        case updatedAt = "updated_at"
    }

    public init(
        identity: String,
        peerIdentity: String,
        lastReadMessageID: String,
        lastReadSeq: UInt64? = nil,
        unreadCount: Int,
        updatedAt: String? = nil
    ) {
        self.identity = identity
        self.peerIdentity = peerIdentity
        self.lastReadMessageID = lastReadMessageID
        self.lastReadSeq = lastReadSeq
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
    }
}

/// DM peer's read receipt — intentionally omits `unread_count` to match the server privacy contract.
public struct MumboPeerReadReceipt: Codable, Equatable, Sendable {
    public let identity: String
    public let lastReadMessageID: String
    public let lastReadSeq: UInt64?
    public let updatedAt: String?
    public let displayName: String?
    public let hasAvatar: Bool?
    public let avatarETag: String?

    enum CodingKeys: String, CodingKey {
        case identity
        case lastReadMessageID = "last_read_message_id"
        case lastReadSeq = "last_read_seq"
        case updatedAt = "updated_at"
        case displayName = "display_name"
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
    }

    public init(
        identity: String,
        lastReadMessageID: String,
        lastReadSeq: UInt64? = nil,
        updatedAt: String? = nil,
        displayName: String? = nil,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil
    ) {
        self.identity = identity
        self.lastReadMessageID = lastReadMessageID
        self.lastReadSeq = lastReadSeq
        self.updatedAt = updatedAt
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }
}

public struct MumboDirectReadCursorResponse: Codable, Equatable, Sendable {
    public let peerIdentity: String
    public let selfCursor: MumboDirectReadCursor
    public let peerCursor: MumboPeerReadReceipt?

    enum CodingKeys: String, CodingKey {
        case peerIdentity = "peer_identity"
        case selfCursor = "self_cursor"
        case peerCursor = "peer_cursor"
    }

    public init(
        peerIdentity: String,
        selfCursor: MumboDirectReadCursor,
        peerCursor: MumboPeerReadReceipt? = nil
    ) {
        self.peerIdentity = peerIdentity
        self.selfCursor = selfCursor
        self.peerCursor = peerCursor
    }
}

public struct DirectConversationListResponse: Codable, Equatable, Sendable {
    public let conversations: [MumboDirectConversation]

    public init(conversations: [MumboDirectConversation] = []) {
        self.conversations = conversations
    }
}

/// Summary of the caller's 1:1 direct-message thread with a peer (`GET /api/v1/direct-messages`).
public struct MumboDirectConversation: Codable, Identifiable, Equatable, Sendable {
    public var id: String { peerIdentity }
    public let peerIdentity: String
    public let peerDisplayName: String?
    public let peerHasAvatar: Bool?
    public let peerAvatarETag: String?
    public let lastMessageID: String
    public let lastMessageSeq: UInt64
    public let lastMessagePreview: String
    public let lastMessageSenderIdentity: String
    public let lastMessageAt: String
    public let unreadCount: Int

    enum CodingKeys: String, CodingKey {
        case peerIdentity = "peer_identity"
        case peerDisplayName = "peer_display_name"
        case peerHasAvatar = "peer_has_avatar"
        case peerAvatarETag = "peer_avatar_etag"
        case lastMessageID = "last_message_id"
        case lastMessageSeq = "last_message_seq"
        case lastMessagePreview = "last_message_preview"
        case lastMessageSenderIdentity = "last_message_sender_identity"
        case lastMessageAt = "last_message_at"
        case unreadCount = "unread_count"
    }

    public init(
        peerIdentity: String,
        peerDisplayName: String? = nil,
        peerHasAvatar: Bool? = nil,
        peerAvatarETag: String? = nil,
        lastMessageID: String,
        lastMessageSeq: UInt64,
        lastMessagePreview: String,
        lastMessageSenderIdentity: String,
        lastMessageAt: String,
        unreadCount: Int = 0
    ) {
        self.peerIdentity = peerIdentity
        self.peerDisplayName = peerDisplayName
        self.peerHasAvatar = peerHasAvatar
        self.peerAvatarETag = peerAvatarETag
        self.lastMessageID = lastMessageID
        self.lastMessageSeq = lastMessageSeq
        self.lastMessagePreview = lastMessagePreview
        self.lastMessageSenderIdentity = lastMessageSenderIdentity
        self.lastMessageAt = lastMessageAt
        self.unreadCount = max(0, unreadCount)
    }

    public var lastMessageDate: Date? {
        MumboChatMessage.parseISO8601Date(lastMessageAt)
    }

    public var resolvedDisplayName: String {
        MumboResolvedIdentitySummary.resolveDisplayLabel(
            displayName: peerDisplayName,
            username: nil,
            userID: peerIdentity,
            isGuest: !peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("usr_")
        )
    }

    public func updating(unreadCount: Int) -> MumboDirectConversation {
        MumboDirectConversation(
            peerIdentity: peerIdentity,
            peerDisplayName: peerDisplayName,
            peerHasAvatar: peerHasAvatar,
            peerAvatarETag: peerAvatarETag,
            lastMessageID: lastMessageID,
            lastMessageSeq: lastMessageSeq,
            lastMessagePreview: lastMessagePreview,
            lastMessageSenderIdentity: lastMessageSenderIdentity,
            lastMessageAt: lastMessageAt,
            unreadCount: max(0, unreadCount)
        )
    }
}

/// Pure policy helpers for fail-closed 1:1 direct-message SSE handling, preview formatting,
/// sorting, and notification gating.
public enum MumboDirectMessagePolicy {
    public static let maxPreviewCharacters: Int = 120

    /// Fail-closed guard for private `direct_message_created` SSE frames.
    /// Returns `true` only when `scope == .direct`, `localIdentity`, `senderIdentity`,
    /// and `recipientIdentity` are all non-empty, and `localIdentity` is one of the two participants.
    public static func isAuthorizedDirectMessageEvent(
        _ message: MumboMessage,
        localIdentity: String?
    ) -> Bool {
        guard message.scope == .direct,
              let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty else {
            return false
        }
        let sender = message.senderIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = message.recipientIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sender.isEmpty, !recipient.isEmpty else { return false }
        return local == sender || local == recipient
    }

    /// Deterministically derives the opposite participant identity for an authorized direct message.
    public static func peerIdentity(
        for message: MumboMessage,
        localIdentity: String
    ) -> String? {
        guard isAuthorizedDirectMessageEvent(message, localIdentity: localIdentity) else {
            return nil
        }
        let local = localIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = message.senderIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = message.recipientIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if local == sender {
            return recipient
        }
        if local == recipient {
            return sender
        }
        return nil
    }

    /// Private ephemeral `direct_message_created` and `typing_updated` frames carry
    /// `id == 0` (SSE `id:` omitted) and must never overwrite or rewind the public
    /// SSE `Last-Event-ID` reconnect cursor.
    public static func shouldAdvancePublicEventID(_ event: MumboServerEvent) -> Bool {
        guard event.type != "direct_message_created",
              event.type != "typing_updated",
              let eventID = event.id,
              eventID > 0 else {
            return false
        }
        return true
    }

    /// Produces a whitespace-collapsed single-line preview matching server `FormatDirectMessagePreview`.
    public static func formatPreview(
        body: String,
        attachmentCount: Int,
        maxCharacters: Int = maxPreviewCharacters
    ) -> String {
        let collapsed = body
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !collapsed.isEmpty {
            if collapsed.count > maxCharacters {
                return String(collapsed.prefix(maxCharacters))
            }
            return collapsed
        }
        if attachmentCount > 0 {
            return "[Image]"
        }
        return ""
    }

    /// Sorts conversations by `lastMessageAt` descending, breaking ties by `peerIdentity` ascending.
    public static func sortConversations(
        _ conversations: [MumboDirectConversation]
    ) -> [MumboDirectConversation] {
        conversations.sorted { lhs, rhs in
            let lDate = lhs.lastMessageDate
            let rDate = rhs.lastMessageDate
            if let lDate, let rDate, lDate != rDate {
                return lDate > rDate
            }
            if lhs.lastMessageAt != rhs.lastMessageAt {
                return lhs.lastMessageAt > rhs.lastMessageAt
            }
            return lhs.peerIdentity < rhs.peerIdentity
        }
    }

    /// Returns `true` only when an incoming DM should surface a notification/sound.
    public static func shouldNotifyDirectMessage(
        notificationsEnabled: Bool,
        directMessageEnabled: Bool,
        isFromSelf: Bool,
        isIgnored: Bool,
        isFocused: Bool
    ) -> Bool {
        guard !isFromSelf, !isIgnored, !isFocused else { return false }
        return notificationsEnabled && directMessageEnabled
    }

    /// Formats unread badge counts with a `99+` cap.
    public static func cappedBadgeText(for count: Int) -> String {
        count > 99 ? "99+" : "\(max(0, count))"
    }
}

public struct DirectMessageListResponse: Codable, Equatable, Sendable {
    public let messages: [MumboMessage]
    public let nextCursor: String?
    public let hasMore: Bool
    public let selfCursor: MumboDirectReadCursor?
    public let peerCursor: MumboPeerReadReceipt?

    enum CodingKeys: String, CodingKey {
        case messages
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
        case selfCursor = "self_cursor"
        case peerCursor = "peer_cursor"
    }

    public init(
        messages: [MumboMessage],
        nextCursor: String? = nil,
        hasMore: Bool,
        selfCursor: MumboDirectReadCursor? = nil,
        peerCursor: MumboPeerReadReceipt? = nil
    ) {
        self.messages = messages
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.selfCursor = selfCursor
        self.peerCursor = peerCursor
    }
}

/// Payload emitted inside `read_cursor_updated` SSE frames.
/// Intentionally omits `unread_count` so private badge counts are never broadcast.
public struct MumboReadCursorEventPayload: Codable, Equatable, Sendable {
    public let scope: String // "channel" | "direct"
    public let identity: String
    public let channelID: String?
    public let peerIdentity: String?
    public let lastReadMessageID: String
    public let lastReadSeq: UInt64?
    public let updatedAt: String
    public let displayName: String?
    public let hasAvatar: Bool?
    public let avatarETag: String?

    enum CodingKeys: String, CodingKey {
        case scope
        case identity
        case channelID = "channel_id"
        case peerIdentity = "peer_identity"
        case lastReadMessageID = "last_read_message_id"
        case lastReadSeq = "last_read_seq"
        case updatedAt = "updated_at"
        case displayName = "display_name"
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
    }

    public init(
        scope: String,
        identity: String,
        channelID: String? = nil,
        peerIdentity: String? = nil,
        lastReadMessageID: String,
        lastReadSeq: UInt64? = nil,
        updatedAt: String,
        displayName: String? = nil,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil
    ) {
        self.scope = scope
        self.identity = identity
        self.channelID = channelID
        self.peerIdentity = peerIdentity
        self.lastReadMessageID = lastReadMessageID
        self.lastReadSeq = lastReadSeq
        self.updatedAt = updatedAt
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }
}

/// Resolved reader entry displayed in watermark avatar stacks, inline summaries,
/// and the Reader Inspector popover/sheet.
public struct MumboMessageReader: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { identity }
    public let identity: String
    public let displayName: String
    public let hasAvatar: Bool?
    public let avatarETag: String?
    public let readAt: String?
    public let readAtDate: Date?
    public let lastReadMessageID: String
    public let lastReadSeq: UInt64?

    public init(
        identity: String,
        displayName: String,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil,
        readAt: String? = nil,
        readAtDate: Date? = nil,
        lastReadMessageID: String,
        lastReadSeq: UInt64? = nil
    ) {
        self.identity = identity
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
        self.readAt = readAt
        self.readAtDate = readAtDate ?? readAt.flatMap { MumboChatMessage.parseISO8601Date($0) }
        self.lastReadMessageID = lastReadMessageID
        self.lastReadSeq = lastReadSeq
    }
}

/// Pure read-receipt policy helpers enforcing monotonic cursor advancement,
/// fail-closed DM privacy isolation, and reader-count calculation.
public enum MumboReadReceiptPolicy {
    /// Fail-closed check for `scope == "direct"` SSE `read_cursor_updated` payloads.
    /// Rejects any event when `localIdentity` is missing/empty or is neither `identity` nor `peer_identity`.
    public static func isAuthorizedDirectEvent(
        _ payload: MumboReadCursorEventPayload,
        localIdentity: String?
    ) -> Bool {
        guard payload.scope == "direct",
              let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty else {
            return false
        }
        let reader = payload.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let peer = payload.peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reader.isEmpty, !peer.isEmpty else { return false }
        return local == reader || local == peer
    }

    /// Returns `true` when `candidate` strictly advances past `current` (monotonic guard).
    public static func shouldAdvance(
        currentMessageID: String?,
        currentSeq: UInt64?,
        candidateMessageID: String,
        candidateSeq: UInt64?
    ) -> Bool {
        let trimmedCandidate = candidateMessageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty else { return false }
        let trimmedCurrent = currentMessageID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedCurrent.isEmpty {
            return true
        }
        if let curSeq = currentSeq, let candSeq = candidateSeq {
            return candSeq > curSeq
        }
        if currentSeq == nil, let candSeq = candidateSeq, candSeq > 0 {
            return true
        }
        return trimmedCandidate != trimmedCurrent && candidateSeq == nil
    }

    /// Returns `true` when a reader cursor at `(cursorMessageID, cursorSeq)` covers the message
    /// at `(messageID, messageSeq)`.
    public static func cursorCoversMessage(
        cursorMessageID: String,
        cursorSeq: UInt64?,
        messageID: String,
        messageSeq: UInt64?
    ) -> Bool {
        guard !cursorMessageID.isEmpty, !messageID.isEmpty else { return false }
        if cursorMessageID == messageID {
            return true
        }
        if let curSeq = cursorSeq, curSeq > 0, let msgSeq = messageSeq, msgSeq > 0 {
            return curSeq >= msgSeq
        }
        return false
    }

    /// Counts distinct non-self readers whose cursor covers the given channel message.
    public static func channelReaderCount(
        cursors: [MumboReadCursor],
        messageID: String,
        messageSeq: UInt64?,
        excludingIdentity: String?
    ) -> Int {
        let excluded = excludingIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
        var readers = Set<String>()
        for cursor in cursors {
            let reader = cursor.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reader.isEmpty, reader != excluded else { continue }
            if cursorCoversMessage(
                cursorMessageID: cursor.lastReadMessageID,
                cursorSeq: cursor.lastReadSeq,
                messageID: messageID,
                messageSeq: messageSeq
            ) {
                readers.insert(reader)
            }
        }
        return readers.count
    }

    /// Returns `true` when a DM peer receipt covers the given outgoing DM message.
    public static func isMessageReadByPeer(
        receipt: MumboPeerReadReceipt?,
        messageID: String,
        messageSeq: UInt64?
    ) -> Bool {
        guard let receipt else { return false }
        return cursorCoversMessage(
            cursorMessageID: receipt.lastReadMessageID,
            cursorSeq: receipt.lastReadSeq,
            messageID: messageID,
            messageSeq: messageSeq
        )
    }

    /// Trims a string and returns `nil` when empty.
    public static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Resolves a reader's display label using the exact 5-step fallback chain:
    /// 1. Local social alias/note (`ParticipantSocialPreference.resolvedDisplayLabel`)
    /// 2. `cursor.displayName`
    /// 3. Live presence participant display name (`PresenceParticipant` / `MumboParticipant`)
    /// 4. History message sender display name
    /// 5. Raw `identity`
    public static func resolveReaderDisplayName(
        identity: String,
        cursorDisplayName: String? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        presenceParticipants: [PresenceParticipant] = [],
        channelParticipants: [MumboParticipant] = [],
        historySenderNames: [String: String] = [:]
    ) -> String {
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let presenceName = presenceParticipants
            .first(where: { $0.identity.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedID })
            .flatMap { nonEmptyTrimmed($0.displayName) }
            ?? channelParticipants
            .first(where: { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedID })
            .flatMap { nonEmptyTrimmed($0.displayName) }
        let baseName = nonEmptyTrimmed(cursorDisplayName)
            ?? presenceName
            ?? nonEmptyTrimmed(historySenderNames[trimmedID])
            ?? trimmedID
        if let pref = socialPreferences[trimmedID] {
            return pref.resolvedDisplayLabel(serverDisplayName: baseName)
        }
        return baseName
    }

    /// Builds a lookup of non-empty history sender display names keyed by trimmed identity.
    /// Later messages take precedence so renamed senders reflect their most recent name.
    public static func historySenderNames(from messages: [MumboChatMessage]) -> [String: String] {
        var result: [String: String] = [:]
        for message in messages {
            guard message.kind != .systemEvent else { continue }
            let id = message.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, let name = nonEmptyTrimmed(message.senderName) else { continue }
            result[id] = name
        }
        return result
    }

    /// Merges optional reader profile metadata without clobbering existing non-nil fields
    /// when omitted by an older server or partial SSE payload.
    /// If `incomingHasAvatar` is explicitly `false`, `avatarETag` is cleared.
    public static func mergedMetadata(
        existingDisplayName: String?,
        existingHasAvatar: Bool?,
        existingAvatarETag: String?,
        incomingDisplayName: String?,
        incomingHasAvatar: Bool?,
        incomingAvatarETag: String?
    ) -> (displayName: String?, hasAvatar: Bool?, avatarETag: String?) {
        let displayName = nonEmptyTrimmed(incomingDisplayName) ?? nonEmptyTrimmed(existingDisplayName)
        let hasAvatar = incomingHasAvatar ?? existingHasAvatar
        let avatarETag: String?
        if incomingHasAvatar == false {
            avatarETag = nil
        } else {
            avatarETag = nonEmptyTrimmed(incomingAvatarETag) ?? nonEmptyTrimmed(existingAvatarETag)
        }
        return (displayName, hasAvatar, avatarETag)
    }

    /// Compares two reader entries deterministically: `updatedAt` DESC, `displayName` ASC, `identity` ASC.
    public static func compareReaders(_ lhs: MumboMessageReader, _ rhs: MumboMessageReader) -> Bool {
        switch (lhs.readAtDate, rhs.readAtDate) {
        case let (lDate?, rDate?) where lDate != rDate:
            return lDate > rDate
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            let lRaw = lhs.readAt ?? ""
            let rRaw = rhs.readAt ?? ""
            if lRaw != rRaw {
                return lRaw > rRaw
            }
        }
        let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }
        if lhs.displayName != rhs.displayName {
            return lhs.displayName < rhs.displayName
        }
        return lhs.identity < rhs.identity
    }

    /// Returns `true` if `candidate` timestamp string is strictly newer than `current`.
    public static func isNewerTimestamp(_ candidate: String?, than current: String?) -> Bool {
        guard let candRaw = nonEmptyTrimmed(candidate) else { return false }
        guard let currRaw = nonEmptyTrimmed(current) else { return true }
        if let candDate = MumboChatMessage.parseISO8601Date(candRaw),
           let currDate = MumboChatMessage.parseISO8601Date(currRaw) {
            return candDate > currDate
        }
        return candRaw > currRaw
    }

    /// Returns distinct readers whose cursor covers the given message, sorted deterministically
    /// (`updatedAt` DESC, `displayName` ASC, `identity` ASC).
    public static func readersForMessage(
        cursors: [MumboReadCursor],
        messageID: String,
        messageSeq: UInt64?,
        excludingIdentity: String? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        presenceParticipants: [PresenceParticipant] = [],
        channelParticipants: [MumboParticipant] = [],
        historySenderNames: [String: String] = [:]
    ) -> [MumboMessageReader] {
        let excluded = nonEmptyTrimmed(excludingIdentity)
        var byIdentity: [String: MumboMessageReader] = [:]
        for cursor in cursors {
            guard let readerID = nonEmptyTrimmed(cursor.identity), readerID != excluded else { continue }
            guard cursorCoversMessage(
                cursorMessageID: cursor.lastReadMessageID,
                cursorSeq: cursor.lastReadSeq,
                messageID: messageID,
                messageSeq: messageSeq
            ) else { continue }
            let resolvedName = resolveReaderDisplayName(
                identity: readerID,
                cursorDisplayName: cursor.displayName,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames
            )
            let readAt = nonEmptyTrimmed(cursor.updatedAt)
            let entry = MumboMessageReader(
                identity: readerID,
                displayName: resolvedName,
                hasAvatar: cursor.hasAvatar,
                avatarETag: nonEmptyTrimmed(cursor.avatarETag),
                readAt: readAt,
                lastReadMessageID: cursor.lastReadMessageID,
                lastReadSeq: cursor.lastReadSeq
            )
            if let existing = byIdentity[readerID] {
                let isFresher = shouldAdvance(
                    currentMessageID: existing.lastReadMessageID,
                    currentSeq: existing.lastReadSeq,
                    candidateMessageID: entry.lastReadMessageID,
                    candidateSeq: entry.lastReadSeq
                ) || (entry.lastReadMessageID == existing.lastReadMessageID && isNewerTimestamp(entry.readAt, than: existing.readAt))
                if isFresher {
                    byIdentity[readerID] = entry
                }
            } else {
                byIdentity[readerID] = entry
            }
        }
        return byIdentity.values.sorted(by: compareReaders)
    }

    /// Maps each reader (excluding `excludingIdentity` and each message's own sender)
    /// to the latest visible channel message covered by their cursor, keyed by `serverMessageID`.
    public static func watermarkReadersByMessage(
        messages: [MumboChatMessage],
        cursors: [MumboReadCursor],
        excludingIdentity: String? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        presenceParticipants: [PresenceParticipant] = [],
        channelParticipants: [MumboParticipant] = [],
        historySenderNames: [String: String]? = nil
    ) -> [String: [MumboMessageReader]] {
        let excluded = nonEmptyTrimmed(excludingIdentity)
        let candidateMessages = messages.filter { message in
            message.kind != .systemEvent
                && message.kind != .directMessage
                && message.deliveryState == .sent
                && nonEmptyTrimmed(message.serverMessageID) != nil
        }
        guard !candidateMessages.isEmpty, !cursors.isEmpty else { return [:] }
        let resolvedHistory = historySenderNames ?? Self.historySenderNames(from: messages)

        // Deduplicate cursors per reader keeping the furthest/freshest cursor.
        var latestCursorByReader: [String: MumboReadCursor] = [:]
        for cursor in cursors {
            guard let readerID = nonEmptyTrimmed(cursor.identity), readerID != excluded else { continue }
            guard nonEmptyTrimmed(cursor.lastReadMessageID) != nil else { continue }
            if let existing = latestCursorByReader[readerID] {
                let shouldReplace = shouldAdvance(
                    currentMessageID: existing.lastReadMessageID,
                    currentSeq: existing.lastReadSeq,
                    candidateMessageID: cursor.lastReadMessageID,
                    candidateSeq: cursor.lastReadSeq
                ) || (cursor.lastReadMessageID == existing.lastReadMessageID && isNewerTimestamp(cursor.updatedAt, than: existing.updatedAt))
                if shouldReplace {
                    latestCursorByReader[readerID] = cursor
                }
            } else {
                latestCursorByReader[readerID] = cursor
            }
        }

        var buckets: [String: [MumboMessageReader]] = [:]
        for (readerID, cursor) in latestCursorByReader {
            guard let landingMessage = candidateMessages.last(where: { message in
                guard let serverID = nonEmptyTrimmed(message.serverMessageID) else { return false }
                guard message.senderID.trimmingCharacters(in: .whitespacesAndNewlines) != readerID else {
                    return false
                }
                return cursorCoversMessage(
                    cursorMessageID: cursor.lastReadMessageID,
                    cursorSeq: cursor.lastReadSeq,
                    messageID: serverID,
                    messageSeq: message.seq
                )
            }), let serverID = nonEmptyTrimmed(landingMessage.serverMessageID) else {
                continue
            }
            let displayName = resolveReaderDisplayName(
                identity: readerID,
                cursorDisplayName: cursor.displayName,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: resolvedHistory
            )
            let reader = MumboMessageReader(
                identity: readerID,
                displayName: displayName,
                hasAvatar: cursor.hasAvatar,
                avatarETag: nonEmptyTrimmed(cursor.avatarETag),
                readAt: nonEmptyTrimmed(cursor.updatedAt),
                lastReadMessageID: cursor.lastReadMessageID,
                lastReadSeq: cursor.lastReadSeq
            )
            buckets[serverID, default: []].append(reader)
        }

        for key in buckets.keys {
            buckets[key]?.sort(by: compareReaders)
        }
        return buckets
    }

    /// Formats a compact localized inline reader summary for channel messages.
    /// - EN: `"Read by Alice"`, `"Read by Alice, Bob"`, `"Read by Alice, Bob +2"`
    /// - ZH: `"Alice 已读"`, `"Alice、Bob 已读"`, `"Alice、Bob 等 4 人已读"`
    public static func formatReaderSummary(
        readers: [MumboMessageReader],
        locale: Locale = .current
    ) -> String {
        guard !readers.isEmpty else { return "" }
        let isChinese = locale.identifier.lowercased().hasPrefix("zh")
            || locale.language.languageCode?.identifier == "zh"
        switch readers.count {
        case 1:
            let first = readers[0].displayName
            return isChinese ? "\(first) 已读" : "Read by \(first)"
        case 2:
            let first = readers[0].displayName
            let second = readers[1].displayName
            return isChinese ? "\(first)、\(second) 已读" : "Read by \(first), \(second)"
        default:
            let first = readers[0].displayName
            let second = readers[1].displayName
            if isChinese {
                return "\(first)、\(second) 等 \(readers.count) 人已读"
            } else {
                let overflow = readers.count - 2
                return "Read by \(first), \(second) +\(overflow)"
            }
        }
    }

    /// Formats an ISO-8601 read timestamp as `HH:mm` in the specified timezone.
    /// Returns `nil` when `raw` is absent or cannot be parsed.
    public static func formatReadTimestamp(
        _ raw: String?,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        guard let trimmed = nonEmptyTrimmed(raw),
              let date = MumboChatMessage.parseISO8601Date(trimmed) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

public struct SetReadCursorRequest: Codable, Equatable, Sendable {
    public let identity: String?
    public let lastReadMessageID: String

    enum CodingKeys: String, CodingKey {
        case identity
        case lastReadMessageID = "last_read_message_id"
    }

    public init(identity: String? = nil, lastReadMessageID: String) {
        self.identity = identity
        self.lastReadMessageID = lastReadMessageID
    }
}

public struct MessageListResponse: Codable, Equatable, Sendable {
    public let messages: [MumboMessage]
    public let nextCursor: String?
    public let hasMore: Bool
    public let readCursor: MumboReadCursor?
    public let readCursors: [MumboReadCursor]?

    enum CodingKeys: String, CodingKey {
        case messages
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
        case readCursor = "read_cursor"
        case readCursors = "read_cursors"
    }

    public init(
        messages: [MumboMessage],
        nextCursor: String? = nil,
        hasMore: Bool,
        readCursor: MumboReadCursor? = nil,
        readCursors: [MumboReadCursor]? = nil
    ) {
        self.messages = messages
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.readCursor = readCursor
        self.readCursors = readCursors
    }
}

// MARK: - Ephemeral Typing Indicators

/// Request body for `POST /api/v1/channels/{id}/typing` and
/// `POST /api/v1/direct-messages/{identity}/typing`.
public struct SetTypingRequest: Codable, Equatable, Sendable {
    public let isTyping: Bool

    enum CodingKeys: String, CodingKey {
        case isTyping = "is_typing"
    }

    public init(isTyping: Bool = true) {
        self.isTyping = isTyping
    }
}

/// Response echoed by `POST /api/v1/channels/{id}/typing` and
/// `POST /api/v1/direct-messages/{identity}/typing`.
public struct TypingStatusResponse: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public let scope: String
    public let channelID: String?
    public let peerIdentity: String?
    public let identity: String
    public let isTyping: Bool
    public let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case scope
        case channelID = "channel_id"
        case peerIdentity = "peer_identity"
        case identity
        case isTyping = "is_typing"
        case expiresAt = "expires_at"
    }

    public init(
        scope: String,
        channelID: String? = nil,
        peerIdentity: String? = nil,
        identity: String,
        isTyping: Bool,
        expiresAt: String? = nil
    ) {
        self.scope = scope
        self.channelID = channelID
        self.peerIdentity = peerIdentity
        self.identity = identity
        self.isTyping = isTyping
        self.expiresAt = expiresAt
    }

    public var debugDescription: String {
        if scope == "direct" {
            return "TypingStatusResponse(scope: direct, identity: <redacted>, peerIdentity: \(peerIdentity == nil ? "nil" : "<redacted>"), isTyping: \(isTyping))"
        }
        return "TypingStatusResponse(scope: \(scope), channelID: \(channelID ?? "nil"), identity: \(identity), isTyping: \(isTyping))"
    }
}

/// Ephemeral typing indicator payload emitted inside `typing_updated` SSE frames.
/// Redacts `identity`, `peerIdentity`, `displayName`, and `avatarETag` in
/// `debugDescription` when `scope == "direct"`.
public struct TypingUpdatedPayload: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public let scope: String // "channel" | "direct"
    public let identity: String
    public let channelID: String?
    public let peerIdentity: String?
    public let isTyping: Bool
    public let expiresAt: String?
    public let updatedAt: String
    public let displayName: String?
    public let hasAvatar: Bool?
    public let avatarETag: String?

    enum CodingKeys: String, CodingKey {
        case scope
        case identity
        case channelID = "channel_id"
        case peerIdentity = "peer_identity"
        case isTyping = "is_typing"
        case expiresAt = "expires_at"
        case updatedAt = "updated_at"
        case displayName = "display_name"
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
    }

    public init(
        scope: String,
        identity: String,
        channelID: String? = nil,
        peerIdentity: String? = nil,
        isTyping: Bool,
        expiresAt: String? = nil,
        updatedAt: String,
        displayName: String? = nil,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil
    ) {
        self.scope = scope
        self.identity = identity
        self.channelID = channelID
        self.peerIdentity = peerIdentity
        self.isTyping = isTyping
        self.expiresAt = expiresAt
        self.updatedAt = updatedAt
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }

    public var debugDescription: String {
        if scope == "direct" {
            return "TypingUpdatedPayload(scope: direct, identity: <redacted>, peerIdentity: \(peerIdentity == nil ? "nil" : "<redacted>"), isTyping: \(isTyping), displayName: \(displayName == nil ? "nil" : "<redacted>"), hasAvatar: \(hasAvatar.map(String.init) ?? "nil"), avatarETag: \(avatarETag == nil ? "nil" : "<redacted>"), expiresAt: \(expiresAt ?? "nil"), updatedAt: \(updatedAt))"
        }
        return "TypingUpdatedPayload(scope: \(scope), channelID: \(channelID ?? "nil"), identity: \(identity), isTyping: \(isTyping), displayName: \(displayName ?? "nil"), hasAvatar: \(hasAvatar.map(String.init) ?? "nil"), expiresAt: \(expiresAt ?? "nil"), updatedAt: \(updatedAt))"
    }
}

/// Resolved active typer entry rendered inside the typing indicator bubble.
public struct TypingParticipant: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { identity }
    public let identity: String
    public let displayName: String
    public let hasAvatar: Bool?
    public let avatarETag: String?
    public let expiresAt: Date
    public let updatedAt: Date

    public init(
        identity: String,
        displayName: String,
        hasAvatar: Bool? = nil,
        avatarETag: String? = nil,
        expiresAt: Date,
        updatedAt: Date
    ) {
        self.identity = identity
        self.displayName = displayName
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
        self.expiresAt = expiresAt
        self.updatedAt = updatedAt
    }
}

/// Pure policy helpers enforcing fail-closed DM typing isolation, clamped local
/// TTL expiry, deterministic ordering, and display-name resolution.
public enum MumboTypingPolicy {
    public static let defaultTTLSeconds: TimeInterval = 6.0
    public static let minTTLSeconds: TimeInterval = 2.0
    public static let maxTTLSeconds: TimeInterval = 10.0
    public static let heartbeatIntervalSeconds: TimeInterval = 3.0
    public static let idleTimeoutSeconds: TimeInterval = 4.0

    /// Fail-closed check for `scope == "direct"` SSE `typing_updated` payloads.
    /// Rejects any event when `localIdentity`, `identity`, or `peerIdentity` is
    /// missing/empty or when `localIdentity` is neither participant.
    public static func isAuthorizedDirectTypingEvent(
        _ payload: TypingUpdatedPayload,
        localIdentity: String?
    ) -> Bool {
        guard payload.scope == "direct",
              let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty else {
            return false
        }
        let sender = payload.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let peer = payload.peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sender.isEmpty, !peer.isEmpty else { return false }
        return local == sender || local == peer
    }

    /// Clamps local typing indicator TTL strictly to `[2.0, 10.0]` seconds
    /// (default `6.0s` when `expiresAt` is absent or unparseable).
    public static func clampedTTL(
        expiresAt: String?,
        now: Date = Date(),
        defaultTTL: TimeInterval = defaultTTLSeconds
    ) -> TimeInterval {
        let raw: TimeInterval
        if let trimmed = MumboReadReceiptPolicy.nonEmptyTrimmed(expiresAt),
           let parsed = MumboChatMessage.parseISO8601Date(trimmed) {
            raw = parsed.timeIntervalSince(now)
        } else {
            raw = defaultTTL
        }
        guard raw.isFinite else {
            return min(max(defaultTTL, minTTLSeconds), maxTTLSeconds)
        }
        return min(max(raw, minTTLSeconds), maxTTLSeconds)
    }

    /// Deterministic ordering: `updatedAt` descending, then `displayName` ascending
    /// (case-insensitive), then `identity` ascending.
    public static func sortParticipants(_ participants: [TypingParticipant]) -> [TypingParticipant] {
        participants.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName < rhs.displayName
            }
            return lhs.identity < rhs.identity
        }
    }

    /// Resolves a typer's display name using the exact 5-step fallback chain:
    /// 1. Local social alias/note (`ParticipantSocialPreference.note`)
    /// 2. Payload `display_name`
    /// 3. Live presence / cached profile (`userProfilesByID`, `presenceParticipants`, `channelParticipants`)
    /// 4. Message history sender display name
    /// 5. Raw `identity`
    public static func resolveDisplayName(
        identity: String,
        payloadDisplayName: String? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        userProfilesByID: [String: MumboUserProfile] = [:],
        presenceParticipants: [PresenceParticipant] = [],
        channelParticipants: [MumboParticipant] = [],
        historySenderNames: [String: String] = [:]
    ) -> String {
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = MumboReadReceiptPolicy.nonEmptyTrimmed(userProfilesByID[trimmedID]?.displayName)
        let presenceName = presenceParticipants
            .first(where: { $0.identity.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedID })
            .flatMap { MumboReadReceiptPolicy.nonEmptyTrimmed($0.displayName) }
            ?? channelParticipants
            .first(where: { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedID })
            .flatMap { MumboReadReceiptPolicy.nonEmptyTrimmed($0.displayName) }
        let baseName = MumboReadReceiptPolicy.nonEmptyTrimmed(payloadDisplayName)
            ?? profileName
            ?? presenceName
            ?? MumboReadReceiptPolicy.nonEmptyTrimmed(historySenderNames[trimmedID])
            ?? trimmedID
        if let pref = socialPreferences[trimmedID] {
            return pref.resolvedDisplayLabel(serverDisplayName: baseName)
        }
        return baseName
    }
}

public struct MumboServerEvent: Codable, Equatable, Sendable {
    public let id: UInt64?
    public let timestamp: String?
    public let type: String
    public let channelID: String?
    public let roomName: String?
    public let identity: String?
    public let action: String?
    public let channel: MumboChannel?
    public let participants: [PresenceParticipant]?
    public let message: MumboMessage?
    public let liveStream: LiveStream?
    public let readCursor: MumboReadCursorEventPayload?
    public let typing: TypingUpdatedPayload?
    public let reaction: MumboMessageReactionsUpdatedPayload?
    public let reason: String?
    public let dropped: UInt64?

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case type
        case channelID = "channel_id"
        case roomName = "room_name"
        case identity
        case action
        case channel
        case participants
        case message
        case liveStream = "live_stream"
        case readCursor = "read_cursor"
        case typing
        case reaction
        case reason
        case dropped
    }

    public init(
        id: UInt64? = nil,
        timestamp: String? = nil,
        type: String,
        channelID: String? = nil,
        roomName: String? = nil,
        identity: String? = nil,
        action: String? = nil,
        channel: MumboChannel? = nil,
        participants: [PresenceParticipant]? = nil,
        message: MumboMessage? = nil,
        liveStream: LiveStream? = nil,
        readCursor: MumboReadCursorEventPayload? = nil,
        typing: TypingUpdatedPayload? = nil,
        reaction: MumboMessageReactionsUpdatedPayload? = nil,
        reason: String? = nil,
        dropped: UInt64? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.type = type
        self.channelID = channelID
        self.roomName = roomName
        self.identity = identity
        self.action = action
        self.channel = channel
        self.participants = participants
        self.message = message
        self.liveStream = liveStream
        self.readCursor = readCursor
        self.typing = typing
        self.reaction = reaction
        self.reason = reason
        self.dropped = dropped
    }
}

/// Pure, zero-dependency incremental parser for `text/event-stream` frames.
public struct MumboSSEEventParser: Sendable {
    private var currentEvent: String?
    private var currentID: String?
    private var dataLines: [String] = []
    private let decoder: JSONDecoder

    public init(decoder: JSONDecoder = JSONDecoder()) {
        self.decoder = decoder
    }

    /// Feeds a single line (without trailing `\r`/`\n`). Returns a decoded
    /// `MumboServerEvent` when a blank line completes an event frame.
    public mutating func feedLine(_ rawLine: String) -> MumboServerEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return finishFrame()
        }
        if line.hasPrefix(":") {
            return nil
        }
        if line.hasPrefix("event:") {
            currentEvent = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("id:") {
            currentID = line.dropFirst("id:".count).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            var value = String(line.dropFirst("data:".count))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            dataLines.append(value)
        }
        return nil
    }

    /// Flushes any buffered trailing frame at EOF.
    public mutating func finishFrame() -> MumboServerEvent? {
        defer {
            currentEvent = nil
            currentID = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        guard let data = payload.data(using: .utf8),
              let decoded = try? decoder.decode(MumboServerEvent.self, from: data) else {
            // Handle `event: lag` frames that omit the `type` JSON field.
            if currentEvent == "lag",
               let data = payload.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let reason = json["reason"] as? String
                let dropped = (json["dropped"] as? NSNumber)?.uint64Value
                return MumboServerEvent(
                    id: currentID.flatMap(UInt64.init),
                    type: "lag",
                    reason: reason,
                    dropped: dropped
                )
            }
            return nil
        }
        let resolvedType = decoded.type.isEmpty ? (currentEvent ?? "") : decoded.type
        guard !resolvedType.isEmpty else { return nil }
        let resolvedID = decoded.id ?? currentID.flatMap(UInt64.init)
        return MumboServerEvent(
            id: resolvedID,
            timestamp: decoded.timestamp,
            type: resolvedType,
            channelID: decoded.channelID,
            roomName: decoded.roomName,
            identity: decoded.identity,
            action: decoded.action,
            channel: decoded.channel,
            participants: decoded.participants,
            message: decoded.message,
            liveStream: decoded.liveStream,
            readCursor: decoded.readCursor,
            typing: decoded.typing,
            reaction: decoded.reaction,
            reason: decoded.reason,
            dropped: decoded.dropped
        )
    }
}

public struct MumboAPIErrorEnvelope: Codable, Equatable, Sendable {
    public struct Detail: Codable, Equatable, Sendable {
        public let code: String
        public let message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public let error: Detail

    public init(error: Detail) {
        self.error = error
    }
}

// MARK: - Client UI & Bookmark Models

public enum MumboBookmarkAuthMode: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case guest
    case account

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .guest: return "Guest"
        case .account: return "Account"
        }
    }
}

public struct MumboServerBookmark: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var baseURLString: String
    public var identity: String
    public var displayName: String
    public var authMode: MumboBookmarkAuthMode
    public var savedUsername: String?
    public var rememberPassword: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case baseURLString
        case identity
        case displayName
        case authMode
        case savedUsername
        case rememberPassword
    }

    public init(
        id: UUID = UUID(),
        name: String,
        baseURLString: String,
        identity: String,
        displayName: String,
        authMode: MumboBookmarkAuthMode = .guest,
        savedUsername: String? = nil,
        rememberPassword: Bool = false
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.identity = identity
        self.displayName = displayName
        self.authMode = authMode
        let cleanUsername = savedUsername?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.savedUsername = (cleanUsername?.isEmpty == false) ? cleanUsername : nil
        self.rememberPassword = authMode == .account ? rememberPassword : false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURLString = try container.decode(String.self, forKey: .baseURLString)
        identity = try container.decode(String.self, forKey: .identity)
        displayName = try container.decode(String.self, forKey: .displayName)
        let decodedMode = try container.decodeIfPresent(MumboBookmarkAuthMode.self, forKey: .authMode) ?? .guest
        authMode = decodedMode
        let decodedUsername = try container.decodeIfPresent(String.self, forKey: .savedUsername)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        savedUsername = (decodedUsername?.isEmpty == false) ? decodedUsername : nil
        rememberPassword = decodedMode == .account
            ? (try container.decodeIfPresent(Bool.self, forKey: .rememberPassword) ?? false)
            : false
    }

    public static let localDevDefault = MumboServerBookmark(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: "Local Dev",
        baseURLString: "http://127.0.0.1:8080",
        identity: "mumbo-user",
        displayName: "Mumbo User"
    )
}

public enum MumboToastType: String, Codable, Equatable, Sendable {
    case info
    case success
    case error
}

public enum MumboToastAction: String, Equatable, Sendable {
    case openAccountAuth
}

public struct MumboToast: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let type: MumboToastType
    public let message: String
    public let actionLabel: String?
    public let action: MumboToastAction?

    public init(
        id: UUID = UUID(),
        type: MumboToastType,
        message: String,
        actionLabel: String? = nil,
        action: MumboToastAction? = nil
    ) {
        self.id = id
        self.type = type
        self.message = message
        self.actionLabel = actionLabel
        self.action = action
    }
}

public struct MumboAudioDevice: Identifiable, Equatable, Hashable, Sendable {
    /// Stable Picker tag sentinel representing the OS system default audio route.
    /// When selected, the transport keeps `selected*DeviceID == nil` and follows
    /// operating-system default route changes automatically.
    public static let systemDefaultID = "__mumbo_system_default__"

    public let id: String
    public let name: String
    public let isDefault: Bool
    public let channelCount: Int

    public init(id: String, name: String, isDefault: Bool = false, channelCount: Int = 2) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.channelCount = max(1, min(MumboInputChannelMapping.maxAllowedChannelIndex, channelCount))
    }

    /// Returns `true` when `id` represents the System Default sentinel (`nil`, empty, or `systemDefaultID`).
    public static func isSystemDefaultSelection(_ id: String?) -> Bool {
        guard let id else { return true }
        return id.isEmpty || id == systemDefaultID
    }

    /// Returns the concrete Picker tag for the given persisted/transport selection.
    /// Always matches either a present device's `id` or `systemDefaultID`, guaranteeing
    /// that SwiftUI `Picker` controls never render blank when devices are missing or unplugged.
    public static func pickerSelection(selectedID: String?, in devices: [MumboAudioDevice]) -> String {
        guard let selectedID,
              !isSystemDefaultSelection(selectedID),
              devices.contains(where: { $0.id == selectedID }) else {
            return systemDefaultID
        }
        return selectedID
    }

    /// Normalizes a stored/transport device ID against the currently available device list,
    /// returning `nil` (follow System Default) when the ID is unset, the sentinel, or unplugged.
    public static func resolveSelectedDeviceID(_ selectedID: String?, in devices: [MumboAudioDevice]) -> String? {
        guard let selectedID,
              !isSystemDefaultSelection(selectedID),
              devices.contains(where: { $0.id == selectedID }) else {
            return nil
        }
        return selectedID
    }

    /// Resolves the effective hardware device currently in use for the given selection.
    public static func resolveEffectiveDevice(selectedID: String?, in devices: [MumboAudioDevice]) -> MumboAudioDevice? {
        if let resolvedID = resolveSelectedDeviceID(selectedID, in: devices),
           let match = devices.first(where: { $0.id == resolvedID }) {
            return match
        }
        return devices.first(where: \.isDefault) ?? devices.first
    }

    /// Display label for the top "System Default" Picker option, including the current
    /// OS default device name when a concrete hardware name is available.
    public static func systemDefaultDisplayLabel(devices: [MumboAudioDevice]) -> String {
        guard let defaultDevice = devices.first(where: \.isDefault) else {
            return "System Default"
        }
        let trimmed = defaultDevice.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if trimmed.isEmpty || lowered == "default" || lowered == "system default" {
            return "System Default"
        }
        return "System Default (\(trimmed))"
    }
}

public struct MumboRecentServer: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var baseURLString: String
    public var identity: String
    public var displayName: String
    public var lastConnectedAt: Date

    public init(
        id: String? = nil,
        name: String,
        baseURLString: String,
        identity: String,
        displayName: String,
        lastConnectedAt: Date = Date()
    ) {
        let normalizedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id ?? "\(normalizedIdentity)@\(normalizedURL)"
        self.name = name
        self.baseURLString = baseURLString
        self.identity = identity
        self.displayName = displayName
        self.lastConnectedAt = lastConnectedAt
    }

    public func asBookmark() -> MumboServerBookmark {
        MumboServerBookmark(
            name: name,
            baseURLString: baseURLString,
            identity: identity,
            displayName: displayName
        )
    }
}

public struct MumboChatMessage: Codable, Identifiable, Equatable, Sendable {
    public enum DeliveryState: String, Codable, Equatable, Sendable {
        case sent
        case sending
        case failed
    }

    public enum Kind: String, Codable, Equatable, Sendable {
        case channel
        case directMessage = "direct_message"
        case systemEvent = "system_event"
        case treeBroadcast = "tree_broadcast"
    }

    public let id: UUID
    public let clientMsgID: String
    public let serverMessageID: String?
    public let seq: UInt64?
    public let senderID: String
    public let senderName: String
    public let recipientID: String?
    public let recipientName: String?
    public let channelID: String
    public let body: String
    public let format: MumboMessageFormat
    public let deliveryState: DeliveryState
    public let failureReason: String?
    public let kind: Kind
    public let attachmentIDs: [String]
    public let mentionIdentities: [String]
    public let mentionAll: Bool
    public let systemEventKey: String?
    public let sentAt: Date
    public let replyToID: String?
    public let editedAt: Date?
    public let deletedAt: Date?
    public let reactions: [MumboReactionSummary]

    public var isEdited: Bool {
        editedAt != nil && deletedAt == nil
    }

    public var isDeleted: Bool {
        deletedAt != nil
    }

    /// Canonical deduplication key reserved for merging live Text Streams with
    /// persistent history (#216).
    public var deduplicationKey: String {
        Self.makeDeduplicationKey(channelID: channelID, messageID: id)
    }

    public var clientMsgDeduplicationKey: String {
        Self.makeClientMsgDeduplicationKey(channelID: channelID, clientMsgID: clientMsgID)
    }

    public static func makeDeduplicationKey(channelID: String, messageID: UUID) -> String {
        "\(channelID)|\(messageID.uuidString.lowercased())"
    }

    public static func makeClientMsgDeduplicationKey(channelID: String, clientMsgID: String) -> String {
        "\(channelID)|client:\(clientMsgID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    enum CodingKeys: String, CodingKey {
        case id
        case clientMsgID = "client_msg_id"
        case serverMessageID = "server_message_id"
        case seq
        case senderID
        case senderName
        case recipientID
        case recipientName
        case channelID
        case body
        case format
        case deliveryState
        case failureReason
        case kind
        case attachmentIDs = "attachment_ids"
        case mentionIdentities = "mention_identities"
        case mentionAll = "mention_all"
        case systemEventKey
        case sentAt
        case replyToID = "reply_to_id"
        case editedAt = "edited_at"
        case deletedAt = "deleted_at"
        case reactions
    }

    public init(
        id: UUID = UUID(),
        clientMsgID: String? = nil,
        serverMessageID: String? = nil,
        seq: UInt64? = nil,
        senderID: String,
        senderName: String,
        recipientID: String? = nil,
        recipientName: String? = nil,
        channelID: String,
        body: String,
        format: MumboMessageFormat = .plain,
        deliveryState: DeliveryState = .sent,
        failureReason: String? = nil,
        kind: Kind = .channel,
        attachmentIDs: [String] = [],
        mentionIdentities: [String] = [],
        mentionAll: Bool = false,
        systemEventKey: String? = nil,
        sentAt: Date = Date(),
        replyToID: String? = nil,
        editedAt: Date? = nil,
        deletedAt: Date? = nil,
        reactions: [MumboReactionSummary] = []
    ) {
        self.id = id
        let resolvedClientMsgID = (clientMsgID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0.lowercased()
        } ?? id.uuidString.lowercased()
        self.clientMsgID = resolvedClientMsgID
        self.serverMessageID = serverMessageID
        self.seq = seq
        self.senderID = senderID
        self.senderName = senderName
        self.recipientID = recipientID
        self.recipientName = recipientName
        self.channelID = channelID
        self.body = body
        self.format = format
        self.deliveryState = deliveryState
        self.failureReason = failureReason
        self.kind = kind
        self.attachmentIDs = attachmentIDs
        self.mentionIdentities = mentionIdentities
        self.mentionAll = (kind == .directMessage) ? false : mentionAll
        self.systemEventKey = systemEventKey
        self.sentAt = sentAt
        self.replyToID = (replyToID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.reactions = reactions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let clientMsgID = try container.decodeIfPresent(String.self, forKey: .clientMsgID)
        let serverMessageID = try container.decodeIfPresent(String.self, forKey: .serverMessageID)
        let seq = try container.decodeIfPresent(UInt64.self, forKey: .seq)
        let senderID = try container.decode(String.self, forKey: .senderID)
        let senderName = try container.decode(String.self, forKey: .senderName)
        let recipientID = try container.decodeIfPresent(String.self, forKey: .recipientID)
        let recipientName = try container.decodeIfPresent(String.self, forKey: .recipientName)
        let channelID = try container.decode(String.self, forKey: .channelID)
        let body = try container.decode(String.self, forKey: .body)
        let format = try container.decodeIfPresent(MumboMessageFormat.self, forKey: .format) ?? .plain
        let deliveryState = try container.decodeIfPresent(DeliveryState.self, forKey: .deliveryState) ?? .sent
        let failureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
        let kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .channel
        let attachmentIDs = try container.decodeIfPresent([String].self, forKey: .attachmentIDs) ?? []
        let mentionIdentities = try container.decodeIfPresent([String].self, forKey: .mentionIdentities) ?? []
        let mentionAll = try container.decodeIfPresent(Bool.self, forKey: .mentionAll) ?? false
        let systemEventKey = try container.decodeIfPresent(String.self, forKey: .systemEventKey)
        let sentAt = try container.decode(Date.self, forKey: .sentAt)
        let replyToID = try container.decodeIfPresent(String.self, forKey: .replyToID)
        let editedAt = try container.decodeIfPresent(Date.self, forKey: .editedAt)
        let deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
        let reactions = try container.decodeIfPresent([MumboReactionSummary].self, forKey: .reactions) ?? []
        self.init(
            id: id,
            clientMsgID: clientMsgID,
            serverMessageID: serverMessageID,
            seq: seq,
            senderID: senderID,
            senderName: senderName,
            recipientID: recipientID,
            recipientName: recipientName,
            channelID: channelID,
            body: body,
            format: format,
            deliveryState: deliveryState,
            failureReason: failureReason,
            kind: kind,
            attachmentIDs: attachmentIDs,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            systemEventKey: systemEventKey,
            sentAt: sentAt,
            replyToID: replyToID,
            editedAt: editedAt,
            deletedAt: deletedAt,
            reactions: reactions
        )
    }

    public func withDeliveryState(_ state: DeliveryState, failureReason: String? = nil) -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            clientMsgID: clientMsgID,
            serverMessageID: serverMessageID,
            seq: seq,
            senderID: senderID,
            senderName: senderName,
            recipientID: recipientID,
            recipientName: recipientName,
            channelID: channelID,
            body: body,
            format: format,
            deliveryState: state,
            failureReason: failureReason,
            kind: kind,
            attachmentIDs: attachmentIDs,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            systemEventKey: systemEventKey,
            sentAt: sentAt,
            replyToID: replyToID,
            editedAt: editedAt,
            deletedAt: deletedAt,
            reactions: reactions
        )
    }

    public func applyingEdit(
        body: String,
        format: MumboMessageFormat? = nil,
        editedAt: Date = Date(),
        mentionIdentities: [String]? = nil,
        mentionAll: Bool? = nil
    ) -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            clientMsgID: clientMsgID,
            serverMessageID: serverMessageID,
            seq: seq,
            senderID: senderID,
            senderName: senderName,
            recipientID: recipientID,
            recipientName: recipientName,
            channelID: channelID,
            body: body,
            format: format ?? self.format,
            deliveryState: deliveryState,
            failureReason: failureReason,
            kind: kind,
            attachmentIDs: attachmentIDs,
            mentionIdentities: mentionIdentities ?? self.mentionIdentities,
            mentionAll: kind == .directMessage ? false : (mentionAll ?? self.mentionAll),
            systemEventKey: systemEventKey,
            sentAt: sentAt,
            replyToID: replyToID,
            editedAt: editedAt,
            deletedAt: deletedAt,
            reactions: reactions
        )
    }

    public func applyingDeletion(deletedAt: Date = Date()) -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            clientMsgID: clientMsgID,
            serverMessageID: serverMessageID,
            seq: seq,
            senderID: senderID,
            senderName: senderName,
            recipientID: recipientID,
            recipientName: recipientName,
            channelID: channelID,
            body: "",
            format: .plain,
            deliveryState: .sent,
            failureReason: nil,
            kind: kind,
            attachmentIDs: [],
            mentionIdentities: [],
            mentionAll: false,
            systemEventKey: nil,
            sentAt: sentAt,
            replyToID: replyToID,
            editedAt: editedAt,
            deletedAt: deletedAt,
            reactions: []
        )
    }

    public func withReactions(_ reactions: [MumboReactionSummary]) -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            clientMsgID: clientMsgID,
            serverMessageID: serverMessageID,
            seq: seq,
            senderID: senderID,
            senderName: senderName,
            recipientID: recipientID,
            recipientName: recipientName,
            channelID: channelID,
            body: body,
            format: format,
            deliveryState: deliveryState,
            failureReason: failureReason,
            kind: kind,
            attachmentIDs: attachmentIDs,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            systemEventKey: systemEventKey,
            sentAt: sentAt,
            replyToID: replyToID,
            editedAt: editedAt,
            deletedAt: deletedAt,
            reactions: reactions
        )
    }

    public func reconciled(with serverMessage: MumboMessage) -> MumboChatMessage {
        let parsedDate = Self.parseISO8601Date(serverMessage.createdAt) ?? sentAt
        let parsedEditedAt = serverMessage.editedAt.flatMap(Self.parseISO8601Date) ?? editedAt
        let parsedDeletedAt = serverMessage.deletedAt.flatMap(Self.parseISO8601Date) ?? deletedAt
        let resolvedName: String = {
            if let name = serverMessage.senderDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
            return senderName
        }()
        let resolvedKind = Self.kind(for: serverMessage.scope)
        let isTombstone = (parsedDeletedAt != nil)
        return MumboChatMessage(
            id: id,
            clientMsgID: serverMessage.clientMsgID,
            serverMessageID: serverMessage.id,
            seq: serverMessage.seq,
            senderID: serverMessage.senderIdentity,
            senderName: resolvedName,
            recipientID: serverMessage.recipientIdentity ?? recipientID,
            recipientName: recipientName,
            channelID: serverMessage.channelID ?? channelID,
            body: isTombstone ? "" : serverMessage.body,
            format: isTombstone ? .plain : serverMessage.format,
            deliveryState: .sent,
            failureReason: nil,
            kind: resolvedKind,
            attachmentIDs: isTombstone ? [] : (serverMessage.attachmentIDs ?? attachmentIDs),
            mentionIdentities: isTombstone ? [] : (serverMessage.mentionIdentities ?? mentionIdentities),
            mentionAll: (isTombstone || resolvedKind == .directMessage) ? false : (serverMessage.mentionAll ?? mentionAll),
            systemEventKey: nil,
            sentAt: parsedDate,
            replyToID: serverMessage.replyToID ?? replyToID,
            editedAt: parsedEditedAt,
            deletedAt: parsedDeletedAt,
            reactions: isTombstone ? [] : (serverMessage.reactions ?? reactions)
        )
    }

    public static func fromServerMessage(
        _ message: MumboMessage,
        defaultChannelID: String = "root",
        recipientName: String? = nil
    ) -> MumboChatMessage {
        let normalizedClientID = message.clientMsgID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parsedUUID = UUID(uuidString: normalizedClientID) ?? UUID()
        let resolvedSenderName: String = {
            if let display = message.senderDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !display.isEmpty {
                return display
            }
            return message.senderIdentity
        }()
        let resolvedChannelID = (message.channelID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? defaultChannelID
        let parsedDate = parseISO8601Date(message.createdAt) ?? Date()
        let parsedEditedAt = message.editedAt.flatMap(parseISO8601Date)
        let parsedDeletedAt = message.deletedAt.flatMap(parseISO8601Date)
        let resolvedKind = kind(for: message.scope)
        let isTombstone = (parsedDeletedAt != nil)
        return MumboChatMessage(
            id: parsedUUID,
            clientMsgID: normalizedClientID.isEmpty ? parsedUUID.uuidString.lowercased() : normalizedClientID,
            serverMessageID: message.id,
            seq: message.seq,
            senderID: message.senderIdentity,
            senderName: resolvedSenderName,
            recipientID: message.recipientIdentity,
            recipientName: recipientName ?? message.recipientIdentity,
            channelID: resolvedChannelID,
            body: isTombstone ? "" : message.body,
            format: isTombstone ? .plain : message.format,
            deliveryState: .sent,
            failureReason: nil,
            kind: resolvedKind,
            attachmentIDs: isTombstone ? [] : (message.attachmentIDs ?? []),
            mentionIdentities: isTombstone ? [] : (message.mentionIdentities ?? []),
            mentionAll: (isTombstone || resolvedKind == .directMessage) ? false : (message.mentionAll ?? false),
            systemEventKey: nil,
            sentAt: parsedDate,
            replyToID: message.replyToID,
            editedAt: parsedEditedAt,
            deletedAt: parsedDeletedAt,
            reactions: isTombstone ? [] : (message.reactions ?? [])
        )
    }

    private static func kind(for scope: MumboMessageScope) -> Kind {
        switch scope {
        case .channel: return .channel
        case .direct: return .directMessage
        case .tree: return .treeBroadcast
        }
    }

    public static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    /// Decodes a remote chat Data Channel payload and rebuilds it using SFU-verified
    /// sender identity/name and the client's active channel ID to prevent sender
    /// spoofing (including self-spoofing) and cross-channel injection.
    public static func decodeRemote(
        data: Data,
        senderIdentity: String?,
        senderName: String?,
        activeChannelID: String,
        localIdentity: String? = nil,
        decoder: JSONDecoder = JSONDecoder()
    ) -> MumboChatMessage? {
        let verifiedSenderID = senderIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedChannelID = activeChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verifiedSenderID.isEmpty, !verifiedChannelID.isEmpty else {
            return nil
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedSenderID == local {
            return nil
        }
        guard let decoded = try? decoder.decode(MumboChatMessage.self, from: data) else {
            return nil
        }
        let trimmedName = senderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedSenderName = trimmedName.isEmpty ? verifiedSenderID : trimmedName
        return MumboChatMessage(
            id: decoded.id,
            clientMsgID: decoded.clientMsgID,
            senderID: verifiedSenderID,
            senderName: verifiedSenderName,
            channelID: verifiedChannelID,
            body: decoded.body,
            format: decoded.format,
            deliveryState: .sent,
            kind: .channel,
            attachmentIDs: decoded.attachmentIDs,
            sentAt: decoded.sentAt
        )
    }
}

// MARK: - Message Grouping, System Event Synthesis & Local Unread Tracking (#24-D4=A)

public enum MumboMessageTimelineItem: Identifiable, Equatable, Sendable {
    case group(MumboMessageGroup)
    case systemEvent(MumboChatMessage)

    public var id: String {
        switch self {
        case let .group(group): return group.id
        case let .systemEvent(event): return "sys-\(event.id.uuidString.lowercased())"
        }
    }
}

public struct MumboMessageGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let senderID: String
    public let senderName: String
    public let kind: MumboChatMessage.Kind
    public let recipientID: String?
    public let recipientName: String?
    public let startedAt: Date
    public var messages: [MumboChatMessage]

    public var lastSentAt: Date {
        messages.last?.sentAt ?? startedAt
    }

    public init(
        id: String,
        senderID: String,
        senderName: String,
        kind: MumboChatMessage.Kind,
        recipientID: String?,
        recipientName: String?,
        startedAt: Date,
        messages: [MumboChatMessage]
    ) {
        self.id = id
        self.senderID = senderID
        self.senderName = senderName
        self.kind = kind
        self.recipientID = recipientID
        self.recipientName = recipientName
        self.startedAt = startedAt
        self.messages = messages
    }
}

public enum MumboMessageGrouper {
    public static let defaultWindowSeconds: TimeInterval = 900 // 15 minutes

    /// Groups consecutive non-system messages from the same sender/kind/recipient when they
    /// fall on the same local calendar day and strictly within `< windowSeconds`
    /// (aligned with `IMessageTimeSeparatorHelper.shouldShowSeparator`'s `>= 900` gap rule),
    /// while keeping synthesized system events as standalone pills.
    public static func group(
        _ messages: [MumboChatMessage],
        windowSeconds: TimeInterval = defaultWindowSeconds,
        calendar: Calendar = .current
    ) -> [MumboMessageTimelineItem] {
        var items: [MumboMessageTimelineItem] = []
        for message in messages {
            if message.kind == .systemEvent {
                items.append(.systemEvent(message))
                continue
            }
            if case var .group(lastGroup) = items.last,
               lastGroup.senderID == message.senderID,
               lastGroup.kind == message.kind,
               lastGroup.recipientID == message.recipientID,
               calendar.isDate(lastGroup.lastSentAt, inSameDayAs: message.sentAt),
               abs(message.sentAt.timeIntervalSince(lastGroup.lastSentAt)) < windowSeconds {
                lastGroup.messages.append(message)
                items[items.count - 1] = .group(lastGroup)
            } else {
                let groupID = "grp-\(message.clientMsgID)-\(message.senderID)"
                items.append(
                    .group(
                        MumboMessageGroup(
                            id: groupID,
                            senderID: message.senderID,
                            senderName: message.senderName,
                            kind: message.kind,
                            recipientID: message.recipientID,
                            recipientName: message.recipientName,
                            startedAt: message.sentAt,
                            messages: [message]
                        )
                    )
                )
            }
        }
        return items
    }
}

/// Pure, Foundation-only calculator resolving the active pinned sender ID header and
/// push-up collision offset for non-lazy chat timelines (macOS `#610`).
public enum MumboStickySenderHeaderCalculator {
    public static let defaultHeaderHeight: Double = 32.0
    public static let defaultRoundingQuantum: Double = 0.5

    public struct Candidate: Equatable, Sendable {
        public let groupID: String
        public let minY: Double
        public let maxY: Double
        public let headerHeight: Double
        public let hasHeader: Bool

        public init(
            groupID: String,
            minY: Double,
            maxY: Double,
            headerHeight: Double,
            hasHeader: Bool
        ) {
            self.groupID = groupID
            self.minY = minY
            self.maxY = maxY
            self.headerHeight = headerHeight
            self.hasHeader = hasHeader
        }
    }

    public struct ResolvedHeader: Equatable, Sendable {
        public let groupID: String
        public let pushOffset: Double
        public let roundedPushOffset: Double

        public init(
            groupID: String,
            pushOffset: Double,
            roundedPushOffset: Double
        ) {
            self.groupID = groupID
            self.pushOffset = pushOffset
            self.roundedPushOffset = roundedPushOffset
        }
    }

    /// Resolves which header-bearing group should pin at `topInset` and its push-up offset
    /// (`min(0, maxY - topInset - headerHeight)`), quantized to `roundingQuantum` with `-0.0`
    /// normalized to `0.0` so callers only mutate UI state when `(groupID, roundedPushOffset)` changes.
    public static func resolve(
        candidates: [Candidate],
        topInset: Double = 0.0,
        roundingQuantum: Double = defaultRoundingQuantum
    ) -> ResolvedHeader? {
        guard topInset.isFinite else { return nil }
        var selected: Candidate?
        for candidate in candidates {
            guard candidate.hasHeader,
                  candidate.minY.isFinite,
                  candidate.maxY.isFinite,
                  candidate.minY < topInset,
                  candidate.maxY > topInset else {
                continue
            }
            if let current = selected {
                if candidate.minY > current.minY {
                    selected = candidate
                }
            } else {
                selected = candidate
            }
        }
        guard let active = selected else { return nil }
        let effectiveHeight = (active.headerHeight.isFinite && active.headerHeight > 0)
            ? active.headerHeight
            : defaultHeaderHeight
        let rawPushOffset = min(0.0, active.maxY - topInset - effectiveHeight)
        let pushOffset = rawPushOffset == 0.0 ? 0.0 : rawPushOffset
        let roundedPushOffset: Double
        if roundingQuantum.isFinite && roundingQuantum > 0 {
            let quantized = (pushOffset / roundingQuantum).rounded() * roundingQuantum
            roundedPushOffset = quantized == 0.0 ? 0.0 : quantized
        } else {
            roundedPushOffset = pushOffset
        }
        return ResolvedHeader(
            groupID: active.groupID,
            pushOffset: pushOffset,
            roundedPushOffset: roundedPushOffset
        )
    }
}

public enum MumboSystemEventSynthesizer {
    /// Diffs two presence snapshots and synthesizes local system-event pills for joins, leaves,
    /// and channel moves. Never includes sensitive metadata or tokens.
    public static func diff(
        previous: [PresenceParticipant],
        next: [PresenceParticipant],
        channelsByID: [String: MumboChannel],
        localIdentity: String? = nil,
        at timestamp: Date = Date()
    ) -> [MumboChatMessage] {
        let prevByID = Dictionary(previous.map { ($0.identity, $0) }, uniquingKeysWith: { _, latest in latest })
        let nextByID = Dictionary(next.map { ($0.identity, $0) }, uniquingKeysWith: { _, latest in latest })
        var events: [MumboChatMessage] = []

        func displayName(for p: PresenceParticipant) -> String {
            let trimmed = p.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? p.identity : trimmed
        }

        func channelLabel(_ channelID: String) -> String {
            channelsByID[channelID]?.name ?? channelID
        }

        for (id, curr) in nextByID.sorted(by: { $0.key < $1.key }) {
            if let localIdentity, id == localIdentity { continue }
            guard let prev = prevByID[id] else {
                let name = displayName(for: curr)
                events.append(
                    MumboChatMessage(
                        senderID: "system",
                        senderName: "System",
                        channelID: curr.channelID,
                        body: "\(name) joined #\(channelLabel(curr.channelID))",
                        kind: .systemEvent,
                        systemEventKey: "join:\(id):\(curr.channelID)",
                        sentAt: timestamp
                    )
                )
                continue
            }
            if prev.channelID != curr.channelID {
                let name = displayName(for: curr)
                events.append(
                    MumboChatMessage(
                        senderID: "system",
                        senderName: "System",
                        channelID: prev.channelID,
                        body: "\(name) moved to #\(channelLabel(curr.channelID))",
                        kind: .systemEvent,
                        systemEventKey: "move_out:\(id):\(prev.channelID)->\(curr.channelID)",
                        sentAt: timestamp
                    )
                )
                events.append(
                    MumboChatMessage(
                        senderID: "system",
                        senderName: "System",
                        channelID: curr.channelID,
                        body: "\(name) entered from #\(channelLabel(prev.channelID))",
                        kind: .systemEvent,
                        systemEventKey: "move_in:\(id):\(prev.channelID)->\(curr.channelID)",
                        sentAt: timestamp
                    )
                )
            }
        }

        for (id, prev) in prevByID.sorted(by: { $0.key < $1.key }) {
            if let localIdentity, id == localIdentity { continue }
            if nextByID[id] == nil {
                let name = displayName(for: prev)
                events.append(
                    MumboChatMessage(
                        senderID: "system",
                        senderName: "System",
                        channelID: prev.channelID,
                        body: "\(name) left #\(channelLabel(prev.channelID))",
                        kind: .systemEvent,
                        systemEventKey: "leave:\(id):\(prev.channelID)",
                        sentAt: timestamp
                    )
                )
            }
        }

        return events
    }

    /// Returns `true` when `event` is identical to the immediately preceding system-event pill
    /// (prevents rapid reconnect flaps from spamming adjacent duplicate pills).
    public static func isAdjacentDuplicate(_ event: MumboChatMessage, in existing: [MumboChatMessage]) -> Bool {
        guard event.kind == .systemEvent,
              let key = event.systemEventKey,
              !key.isEmpty,
              let last = existing.last,
              last.kind == .systemEvent else {
            return false
        }
        return last.systemEventKey == key
    }
}

public struct MumboUnreadTracker: Equatable, Sendable {
    public private(set) var channelCounts: [String: Int] = [:]
    public private(set) var channelMentionCounts: [String: Int] = [:]
    public private(set) var directPeerCounts: [String: Int] = [:]

    public init() {}

    public var totalCount: Int {
        channelCounts.values.reduce(0, +) + directPeerCounts.values.reduce(0, +)
    }

    public func count(forChannel channelID: String) -> Int {
        channelCounts[channelID] ?? 0
    }

    public func mentionCount(forChannel channelID: String) -> Int {
        channelMentionCounts[channelID] ?? 0
    }

    public func count(forDirectPeer peerID: String) -> Int {
        directPeerCounts[peerID] ?? 0
    }

    @discardableResult
    public mutating func recordChannelMessage(
        channelID: String,
        isFocused: Bool,
        isFromSelf: Bool,
        isIgnored: Bool
    ) -> Int {
        guard !isFocused, !isFromSelf, !isIgnored else {
            return channelCounts[channelID] ?? 0
        }
        let next = (channelCounts[channelID] ?? 0) + 1
        channelCounts[channelID] = next
        return next
    }

    @discardableResult
    public mutating func recordChannelMention(
        channelID: String,
        isFocused: Bool,
        isFromSelf: Bool,
        isIgnored: Bool
    ) -> Int {
        guard !isFocused, !isFromSelf, !isIgnored else {
            return channelMentionCounts[channelID] ?? 0
        }
        let next = (channelMentionCounts[channelID] ?? 0) + 1
        channelMentionCounts[channelID] = next
        return next
    }

    @discardableResult
    public mutating func recordDirectMessage(
        peerID: String,
        isFocused: Bool,
        isFromSelf: Bool,
        isIgnored: Bool
    ) -> Int {
        guard !isFocused, !isFromSelf, !isIgnored else {
            return directPeerCounts[peerID] ?? 0
        }
        let next = (directPeerCounts[peerID] ?? 0) + 1
        directPeerCounts[peerID] = next
        return next
    }

    public mutating func setChannelCount(_ count: Int, for channelID: String) {
        let clamped = max(0, count)
        if clamped == 0 {
            channelCounts.removeValue(forKey: channelID)
        } else {
            channelCounts[channelID] = clamped
        }
    }

    public mutating func setChannelMentionCount(_ count: Int, for channelID: String) {
        let clamped = max(0, count)
        if clamped == 0 {
            channelMentionCounts.removeValue(forKey: channelID)
        } else {
            channelMentionCounts[channelID] = clamped
        }
    }

    public mutating func setDirectPeerCount(_ count: Int, for peerID: String) {
        let clamped = max(0, count)
        if clamped == 0 {
            directPeerCounts.removeValue(forKey: peerID)
        } else {
            directPeerCounts[peerID] = clamped
        }
    }

    public mutating func clearChannel(_ channelID: String) {
        channelCounts.removeValue(forKey: channelID)
        channelMentionCounts.removeValue(forKey: channelID)
    }

    public mutating func clearDirectPeer(_ peerID: String) {
        directPeerCounts.removeValue(forKey: peerID)
    }

    public mutating func reset() {
        channelCounts.removeAll()
        channelMentionCounts.removeAll()
        directPeerCounts.removeAll()
    }
}

public struct MumboConnectionStats: Equatable, Sendable {
    public let serverName: String
    public let roomName: String
    public let channelName: String
    public let connectionQuality: String
    public let rttMs: Double?
    public let inboundBitrateKbps: Double
    public let outboundBitrateKbps: Double
    public let packetsLost: Int64
    public let jitterMs: Double?
    public let audioCodec: String
    public let sampleRateHz: Int
    public let activeInputPluginCount: Int
    public let activeMasterPluginCount: Int
    public let updatedAt: Date

    public init(
        serverName: String,
        roomName: String,
        channelName: String,
        connectionQuality: String = "unknown",
        rttMs: Double? = nil,
        inboundBitrateKbps: Double = 0,
        outboundBitrateKbps: Double = 0,
        packetsLost: Int64 = 0,
        jitterMs: Double? = nil,
        audioCodec: String = "opus",
        sampleRateHz: Int = 48_000,
        activeInputPluginCount: Int = 0,
        activeMasterPluginCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.serverName = serverName
        self.roomName = roomName
        self.channelName = channelName
        self.connectionQuality = connectionQuality
        self.rttMs = rttMs
        self.inboundBitrateKbps = inboundBitrateKbps
        self.outboundBitrateKbps = outboundBitrateKbps
        self.packetsLost = packetsLost
        self.jitterMs = jitterMs
        self.audioCodec = audioCodec
        self.sampleRateHz = sampleRateHz
        self.activeInputPluginCount = activeInputPluginCount
        self.activeMasterPluginCount = activeMasterPluginCount
        self.updatedAt = updatedAt
    }
}

public enum MumboTransmitMode: String, Codable, CaseIterable, Equatable, Sendable {
    case vad
    case ptt
    case continuous

    public var displayName: String {
        switch self {
        case .vad: return "Voice Activity"
        case .ptt: return "Push to Talk"
        case .continuous: return "Continuous"
        }
    }
}

// MARK: - Channel Tree & Participant Models

public struct MumboChannelNode: Identifiable, Equatable, Sendable {
    public var id: String { channel.id }
    public let channel: MumboChannel
    public let children: [MumboChannelNode]

    public init(channel: MumboChannel, children: [MumboChannelNode] = []) {
        self.channel = channel
        self.children = children
    }

    /// Pure sidebar display classification derived from `channel.lockState` and child presence.
    public var presentationKind: MumboChannelPresentationKind {
        channel.presentationKind(hasChildren: !children.isEmpty)
    }

    /// Whether the caller can enter this node directly.
    public var isEnterable: Bool {
        channel.isEnterable
    }

    /// Builds a deterministic hierarchical tree sorted by `(position, lower(name), id)`.
    /// Channels whose `parentID` is nil or missing from `channels` become top-level roots.
    /// Cyclic parent graphs (including self-parenting) are not dropped: after building normal
    /// roots, remaining unplaced cycle members are deterministically promoted as fallback roots
    /// in `(position, lower(name), id)` order without duplicating channel IDs.
    public static func buildTree(from channels: [MumboChannel]) -> [MumboChannelNode] {
        let knownIDs = Set(channels.map(\.id))
        var grouped: [String?: [MumboChannel]] = [:]

        for channel in channels {
            let parentKey: String? = {
                guard let parentID = channel.parentID, knownIDs.contains(parentID) else {
                    return nil
                }
                return parentID
            }()
            grouped[parentKey, default: []].append(channel)
        }

        func compareChannels(_ lhs: MumboChannel, _ rhs: MumboChannel) -> Bool {
            if lhs.position != rhs.position {
                return lhs.position < rhs.position
            }
            let lhsName = lhs.name.lowercased()
            let rhsName = rhs.name.lowercased()
            if lhsName != rhsName {
                return lhsName.utf8.lexicographicallyPrecedes(rhsName.utf8)
            }
            return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
        }

        var placed = Set<String>()

        func makeSubtree(for channel: MumboChannel) -> MumboChannelNode? {
            guard placed.insert(channel.id).inserted else {
                return nil
            }
            return MumboChannelNode(channel: channel, children: makeChildren(of: channel.id))
        }

        func makeChildren(of parentID: String?) -> [MumboChannelNode] {
            let items = (grouped[parentID] ?? []).sorted(by: compareChannels)
            return items.compactMap(makeSubtree(for:))
        }

        var roots = makeChildren(of: nil)
        let remaining = channels.filter { !placed.contains($0.id) }.sorted(by: compareChannels)
        for channel in remaining {
            if let node = makeSubtree(for: channel) {
                roots.append(node)
            }
        }
        return roots
    }

    /// Filters a channel tree by channel name, description, or participant display name/identity.
    /// Ancestor channels are preserved when any descendant channel or participant matches.
    public static func filter(
        _ nodes: [MumboChannelNode],
        participantsByChannel: [String: [MumboParticipant]],
        query: String
    ) -> [MumboChannelNode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nodes }

        func filterNode(_ node: MumboChannelNode) -> MumboChannelNode? {
            let filteredChildren = node.children.compactMap(filterNode)
            let channelMatches = node.channel.name.localizedCaseInsensitiveContains(trimmed)
                || node.channel.description.localizedCaseInsensitiveContains(trimmed)
            let participantMatches = (participantsByChannel[node.id] ?? []).contains { participant in
                participant.displayName.localizedCaseInsensitiveContains(trimmed)
                    || participant.id.localizedCaseInsensitiveContains(trimmed)
            }

            if channelMatches || participantMatches || !filteredChildren.isEmpty {
                return MumboChannelNode(channel: node.channel, children: filteredChildren)
            }
            return nil
        }

        return nodes.compactMap(filterNode)
    }

    /// Flattens the tree into `(channel, depth)` pairs for list/outline rendering.
    public static func flatten(_ nodes: [MumboChannelNode], depth: Int = 0) -> [(channel: MumboChannel, depth: Int)] {
        nodes.flatMap { node in
            [(node.channel, depth)] + flatten(node.children, depth: depth + 1)
        }
    }

    /// Compares two channels identically to Rust `mumbo-core`: `(position, lower(name).utf8, id.utf8)`.
    public static func compareChannels(_ lhs: MumboChannel, _ rhs: MumboChannel) -> Bool {
        if lhs.position != rhs.position {
            return lhs.position < rhs.position
        }
        let lhsName = lhs.name.lowercased()
        let rhsName = rhs.name.lowercased()
        if lhsName != rhsName {
            return lhsName.utf8.lexicographicallyPrecedes(rhsName.utf8)
        }
        return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
    }

    /// Returns all descendant channel IDs of `channelID`, safely guarding against pre-existing cycles.
    public static func descendantIDs(of channelID: String, in channels: [MumboChannel]) -> Set<String> {
        var childrenByParent: [String: [String]] = [:]
        for channel in channels {
            if let parentID = channel.parentID {
                childrenByParent[parentID, default: []].append(channel.id)
            }
        }
        var visited = Set<String>()
        var stack = childrenByParent[channelID] ?? []
        while let current = stack.popLast() {
            guard current != channelID, visited.insert(current).inserted else { continue }
            if let nextChildren = childrenByParent[current] {
                stack.append(contentsOf: nextChildren)
            }
        }
        return visited
    }

    /// Returns valid parent channels for moving `channelID` (excludes self and all descendants),
    /// ordered deterministically by `buildTree` pre-order traversal.
    public static func eligibleParents(for channelID: String, in channels: [MumboChannel]) -> [MumboChannel] {
        var excluded = descendantIDs(of: channelID, in: channels)
        excluded.insert(channelID)
        let tree = buildTree(from: channels)
        return flatten(tree)
            .map(\.channel)
            .filter { !excluded.contains($0.id) }
    }

    /// Builds a human-readable slash-delimited path for `channelID` (cycle-safe).
    public static func channelPath(for channelID: String, in channels: [MumboChannel]) -> String {
        let byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard var current = byID[channelID] else { return channelID }
        var segments: [String] = [current.name]
        var seen: Set<String> = [current.id]
        while let parentID = current.parentID, !seen.contains(parentID), let parent = byID[parentID] {
            seen.insert(parentID)
            segments.append(parent.name)
            current = parent
        }
        return segments.reversed().joined(separator: " / ")
    }

    /// Deterministically orders visible channels into top-level `pinned` and remaining `tree` sections.
    /// Mirrors `mumbo_core::order_channels_with_pin_hide`:
    /// - When `showHidden` is `false`, channels in `hiddenIDs` (and their subtrees) are omitted.
    /// - Visible channels in `pinnedIDs` appear exactly once in `pinned` (sorted by `(position, lower(name).utf8, id.utf8)`).
    /// - Pinned channels are removed from `tree` without duplication; their visible non-pinned children
    ///   are promoted upward so no visible channel is ever lost.
    public static func orderWithPinAndHide(
        channels: [MumboChannel],
        pinnedIDs: Set<String>,
        hiddenIDs: Set<String>,
        showHidden: Bool
    ) -> OrderedChannelSections {
        let fullTree = buildTree(from: channels)
        var pinned: [MumboChannel] = []

        func prune(_ nodes: [MumboChannelNode]) -> [MumboChannelNode] {
            var remaining: [MumboChannelNode] = []
            for node in nodes {
                if !showHidden && hiddenIDs.contains(node.id) {
                    continue
                }
                let prunedChildren = prune(node.children)
                if pinnedIDs.contains(node.id) {
                    pinned.append(node.channel)
                    remaining.append(contentsOf: prunedChildren)
                } else {
                    remaining.append(MumboChannelNode(channel: node.channel, children: prunedChildren))
                }
            }
            remaining.sort { compareChannels($0.channel, $1.channel) }
            return remaining
        }

        let remainingTree = prune(fullTree)
        pinned.sort(by: compareChannels)
        return OrderedChannelSections(pinned: pinned, tree: remainingTree)
    }
}

// MARK: - Channel Lock State, Edit Validation, Pin/Hide & Password Prompt Models

/// Visual 3-state lock badge classification for channels.
public enum MumboChannelLockState: String, Equatable, Sendable {
    /// Channel has no password and caller is not ACL-blocked from entering.
    case open
    /// Channel requires a password (`has_password == true`) and caller is not ACL-blocked.
    case passwordProtected
    /// Caller lacks `enter` ACL permission (`my_permissions.enter == false`).
    case restricted

    public var accessibilityLabel: String {
        switch self {
        case .open:
            return "Open channel"
        case .passwordProtected:
            return "Password required"
        case .restricted:
            return "Restricted channel"
        }
    }
}

/// Pure sidebar display and interaction classification derived from ACL state and tree structure.
/// No separate server-side category/folder entity is required.
public enum MumboChannelPresentationKind: String, Equatable, Sendable {
    /// Enterable channel without a password (`lockState == .open`).
    case channel
    /// Enterable channel requiring a password (`lockState == .passwordProtected`).
    case passwordChannel
    /// Non-enterable parent node (`lockState == .restricted` && has children), styled as a category/folder.
    case categoryFolder
    /// Non-enterable leaf node (`lockState == .restricted` && no children), styled as restricted.
    case restrictedChannel

    /// Whether the caller is permitted to join this node.
    public var isEnterable: Bool {
        switch self {
        case .channel, .passwordChannel:
            return true
        case .categoryFolder, .restrictedChannel:
            return false
        }
    }

    /// Whether this node represents a structural folder/category grouping.
    public var isCategoryFolder: Bool {
        self == .categoryFolder
    }

    /// Whether the context menu should expose `Join Channel` / `Rejoin Channel`.
    public var showsJoinAction: Bool {
        isEnterable
    }

    public var accessibilityLabel: String {
        switch self {
        case .channel:
            return "Channel"
        case .passwordChannel:
            return "Password-protected channel"
        case .categoryFolder:
            return "Category folder"
        case .restrictedChannel:
            return "Restricted channel"
        }
    }
}

/// Tri-state password intent for channel updates. Redacts secret value in debug/string descriptions.
public enum MumboChannelPasswordAction: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case keep
    case set(String)
    case clear

    public var description: String {
        switch self {
        case .keep: return "keep"
        case .set: return "set(<redacted>)"
        case .clear: return "clear"
        }
    }

    public var debugDescription: String { description }
}

/// Local validation errors before submitting `PATCH /api/v1/channels/{id}`.
public enum MumboChannelEditValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case rootCannotBeRenamed
    case rootCannotBeMoved
    case cycleDetected

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Channel name is required."
        case .rootCannotBeRenamed:
            return "The root channel cannot be renamed."
        case .rootCannotBeMoved:
            return "The root channel cannot be moved."
        case .cycleDetected:
            return "A channel cannot be moved into itself or one of its sub-channels."
        }
    }
}

/// Deterministic ordered channel sections separating local pinned channels from the remaining hierarchy.
public struct OrderedChannelSections: Equatable, Sendable {
    public let pinned: [MumboChannel]
    public let tree: [MumboChannelNode]

    public init(pinned: [MumboChannel], tree: [MumboChannelNode]) {
        self.pinned = pinned
        self.tree = tree
    }

    public var isEmpty: Bool {
        pinned.isEmpty && tree.isEmpty
    }
}

/// Server-scoped local channel display preferences (pinned & hidden IDs).
public struct ChannelDisplayPreferences: Codable, Equatable, Sendable {
    public var pinnedChannelIDs: [String]
    public var hiddenChannelIDs: [String]

    enum CodingKeys: String, CodingKey {
        case pinnedChannelIDs = "pinned_channel_ids"
        case hiddenChannelIDs = "hidden_channel_ids"
    }

    public init(pinnedChannelIDs: [String] = [], hiddenChannelIDs: [String] = []) {
        self.pinnedChannelIDs = Array(Set(pinnedChannelIDs)).sorted()
        self.hiddenChannelIDs = Array(Set(hiddenChannelIDs)).sorted()
    }

    public var isEmpty: Bool {
        pinnedChannelIDs.isEmpty && hiddenChannelIDs.isEmpty
    }
}

/// Transient prompt state when a user-initiated join requires a channel password.
/// Never stores plaintext passwords.
public struct PendingChannelPasswordPrompt: Identifiable, Equatable, Sendable {
    public var id: String { channel.id }
    public let channel: MumboChannel
    public let errorMessage: String?
    public let isRetry: Bool

    public init(channel: MumboChannel, errorMessage: String? = nil, isRetry: Bool = false) {
        self.channel = channel
        self.errorMessage = errorMessage
        self.isRetry = isRetry
    }
}

public struct PendingChannelMovePasswordPrompt: Identifiable, Equatable, Sendable {
    public var id: String { "\(participant.id)->\(targetChannel.id)" }
    public let participant: MumboParticipant
    public let targetChannel: MumboChannel
    public let reason: String?
    public let errorMessage: String?
    public let isRetry: Bool

    public var asChannelPasswordPrompt: PendingChannelPasswordPrompt {
        PendingChannelPasswordPrompt(
            channel: targetChannel,
            errorMessage: errorMessage,
            isRetry: isRetry
        )
    }

    public init(
        participant: MumboParticipant,
        targetChannel: MumboChannel,
        reason: String? = nil,
        errorMessage: String? = nil,
        isRetry: Bool = false
    ) {
        self.participant = participant
        self.targetChannel = targetChannel
        self.reason = reason
        self.errorMessage = errorMessage
        self.isRetry = isRetry
    }
}

// MARK: - Restricted Markdown Parser (No WebView, No Raw HTML)

public enum MumboRestrictedMarkdown {
    public static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto", "mumbo"]

    public enum InlineRun: Equatable, Sendable {
        case text(String)
        case bold(String)
        case italic(String)
        case code(String)
        case strikethrough(String)
        case link(label: String, url: URL)
    }

    public enum Block: Equatable, Sendable {
        case heading(level: Int, runs: [InlineRun])
        case bullet(runs: [InlineRun])
        case quote(runs: [InlineRun])
        case paragraph(runs: [InlineRun])
    }

    /// Parses restricted Markdown into safe blocks. Raw HTML tags are preserved strictly as plain
    /// escaped text (never interpreted), and links with non-allowlisted schemes (`javascript:`,
    /// `data:`, `file:`, etc.) degrade to plain label text.
    public static func parse(_ raw: String, detectAutoLinks: Bool = false) -> [Block] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [Block] = []
        var paragraphLines: [String] = []

        func parseLineRuns(_ text: String) -> [InlineRun] {
            let base = parseInline(text)
            return detectAutoLinks ? expandAutoLinks(in: base) : base
        }

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: "\n")
            paragraphLines.removeAll(keepingCapacity: true)
            let runs = parseLineRuns(joined)
            if !runs.isEmpty {
                blocks.append(.paragraph(runs: runs))
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if let heading = parseHeading(trimmed, detectAutoLinks: detectAutoLinks) {
                flushParagraph()
                blocks.append(heading)
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                let content = String(trimmed.dropFirst(2))
                blocks.append(.bullet(runs: parseLineRuns(content)))
            } else if trimmed.hasPrefix("> ") {
                flushParagraph()
                let content = String(trimmed.dropFirst(2))
                blocks.append(.quote(runs: parseLineRuns(content)))
            } else {
                paragraphLines.append(trimmed)
            }
        }
        flushParagraph()
        return blocks
    }

    /// Parses inline restricted Markdown and optionally promotes bare allowlisted URLs
    /// (`http://`, `https://`, `mailto:`, `mumbo://`) inside plain text runs to safe links.
    public static func parseInlineWithAutoLinks(_ input: String) -> [InlineRun] {
        expandAutoLinks(in: parseInline(input))
    }

    /// Expands bare allowlisted URLs within `.text` runs while leaving code spans,
    /// formatted spans, raw HTML tags, and dangerous schemes untouched.
    public static func expandAutoLinks(in runs: [InlineRun]) -> [InlineRun] {
        var expanded: [InlineRun] = []
        for run in runs {
            guard case let .text(text) = run else {
                expanded.append(run)
                continue
            }
            expanded.append(contentsOf: splitAutoLinks(in: text))
        }
        return expanded
    }

    private static let autoLinkRegex: NSRegularExpression? = {
        let schemePart = #"(?:https?|mumbo)://[^\s<>"]+|mailto:[^\s<>"]+"#
        let wwwPart = #"www\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+(?::\d{1,5})?(?:/[^\s<>"]*)?"#
        let bareDomainPart = #"(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:com|org|net|io|dev|app|ai|cn|co|me|gg|tv|edu|gov|uk|jp|de|fr|kr|hk|tw|xyz|info|site|cloud|tech|live|news|blog|wiki|link)(?::\d{1,5})?(?:/[^\s<>"]*)?(?![A-Za-z0-9])"#
        return try? NSRegularExpression(
            pattern: "(?i)(?<![A-Za-z0-9+.\\-:@/])(\(schemePart)|\(wwwPart)|\(bareDomainPart))",
            options: []
        )
    }()

    private static func splitAutoLinks(in text: String) -> [InlineRun] {
        guard let regex = autoLinkRegex else {
            return text.isEmpty ? [] : [.text(text)]
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else {
            return text.isEmpty ? [] : [.text(text)]
        }
        var result: [InlineRun] = []
        var cursor = 0
        for match in matches {
            let matchRange = match.range(at: 1)
            guard matchRange.location != NSNotFound else { continue }
            if matchRange.location > cursor {
                let prefix = nsText.substring(with: NSRange(location: cursor, length: matchRange.location - cursor))
                if !prefix.isEmpty { result.append(.text(prefix)) }
            }
            let rawCandidate = nsText.substring(with: matchRange)
            let (trimmedURL, trailingPunctuation) = trimTrailingLinkPunctuation(rawCandidate)
            let normalizedForURL: String
            if trimmedURL.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression) != nil {
                normalizedForURL = trimmedURL
            } else {
                normalizedForURL = "https://\(trimmedURL)"
            }
            if let safeURL = sanitizeURL(normalizedForURL) {
                result.append(.link(label: trimmedURL, url: safeURL))
                if !trailingPunctuation.isEmpty {
                    result.append(.text(trailingPunctuation))
                }
            } else {
                result.append(.text(rawCandidate))
            }
            cursor = matchRange.location + matchRange.length
        }
        if cursor < nsText.length {
            let suffix = nsText.substring(from: cursor)
            if !suffix.isEmpty { result.append(.text(suffix)) }
        }
        return result
    }

    private static func trimTrailingLinkPunctuation(_ raw: String) -> (String, String) {
        var value = raw
        var trailing = ""
        let simplePunctuation: Set<Character> = [".", ",", ";", ":", "!", "?", "。", "，", "；", "：", "！", "？", "）", "】"]
        while let last = value.last {
            if simplePunctuation.contains(last) {
                trailing.insert(last, at: trailing.startIndex)
                value.removeLast()
            } else if last == ")" {
                let openCount = value.filter { $0 == "(" }.count
                let closeCount = value.filter { $0 == ")" }.count
                if closeCount > openCount {
                    trailing.insert(last, at: trailing.startIndex)
                    value.removeLast()
                } else {
                    break
                }
            } else {
                break
            }
        }
        return (value, trailing)
    }

    /// Validates a Markdown link URL against the strict scheme allowlist.
    public static func sanitizeURL(_ rawURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedLinkSchemes.contains(scheme) else {
            return nil
        }
        return url
    }

    private static func parseHeading(_ line: String, detectAutoLinks: Bool = false) -> Block? {
        var hashes = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == "#", hashes < 6 {
            hashes += 1
            idx = line.index(after: idx)
        }
        guard hashes > 0, idx < line.endIndex, line[idx] == " " else {
            return nil
        }
        let content = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        let base = parseInline(content)
        return .heading(level: min(hashes, 3), runs: detectAutoLinks ? expandAutoLinks(in: base) : base)
    }

    public static func parseInline(_ input: String) -> [InlineRun] {
        var runs: [InlineRun] = []
        var buffer = ""
        var idx = input.startIndex

        func appendText(_ value: String) {
            guard !value.isEmpty else { return }
            if case let .text(existing) = runs.last {
                runs[runs.count - 1] = .text(existing + value)
            } else {
                runs.append(.text(value))
            }
        }

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            appendText(buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func findBalancedCloseParen(after openIndex: String.Index) -> String.Index? {
            var depth = 1
            var cursor = input.index(after: openIndex)
            while cursor < input.endIndex {
                if input[cursor] == "(" {
                    depth += 1
                } else if input[cursor] == ")" {
                    depth -= 1
                    if depth == 0 {
                        return cursor
                    }
                }
                cursor = input.index(after: cursor)
            }
            return nil
        }

        while idx < input.endIndex {
            // Inline code: `...`
            if input[idx] == "`",
               let close = input[input.index(after: idx)...].firstIndex(of: "`") {
                flushBuffer()
                let content = String(input[input.index(after: idx)..<close])
                runs.append(.code(content))
                idx = input.index(after: close)
                continue
            }

            // Link: [label](url) with balanced parentheses inside url
            if input[idx] == "[",
               let closeBracket = input[input.index(after: idx)...].firstIndex(of: "]"),
               case let afterBracket = input.index(after: closeBracket),
               afterBracket < input.endIndex,
               input[afterBracket] == "(",
               let closeParen = findBalancedCloseParen(after: afterBracket) {
                flushBuffer()
                let label = String(input[input.index(after: idx)..<closeBracket])
                let urlText = String(input[input.index(after: afterBracket)..<closeParen])
                if let safeURL = sanitizeURL(urlText) {
                    runs.append(.link(label: label.isEmpty ? safeURL.absoluteString : label, url: safeURL))
                } else {
                    appendText(label)
                }
                idx = input.index(after: closeParen)
                continue
            }

            // Bold: **...**
            if input[idx...].hasPrefix("**"),
               let startContent = input.index(idx, offsetBy: 2, limitedBy: input.endIndex),
               let closeRange = input[startContent...].range(of: "**") {
                flushBuffer()
                let content = String(input[startContent..<closeRange.lowerBound])
                runs.append(.bold(content))
                idx = closeRange.upperBound
                continue
            }

            // Strikethrough: ~~...~~
            if input[idx...].hasPrefix("~~"),
               let startContent = input.index(idx, offsetBy: 2, limitedBy: input.endIndex),
               let closeRange = input[startContent...].range(of: "~~") {
                flushBuffer()
                let content = String(input[startContent..<closeRange.lowerBound])
                runs.append(.strikethrough(content))
                idx = closeRange.upperBound
                continue
            }

            // Italic: *...*
            if input[idx] == "*",
               let startContent = input.index(idx, offsetBy: 1, limitedBy: input.endIndex),
               startContent < input.endIndex,
               input[startContent] != " ",
               let close = input[startContent...].firstIndex(of: "*") {
                flushBuffer()
                let content = String(input[startContent..<close])
                runs.append(.italic(content))
                idx = input.index(after: close)
                continue
            }

            buffer.append(input[idx])
            idx = input.index(after: idx)
        }

        flushBuffer()
        return runs
    }
}

public enum MumboTalkingState: String, Codable, Equatable, Sendable {
    case passive
    case talking
}

public struct MumboParticipant: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let channelID: String
    public var isMuted: Bool
    public var isDeafened: Bool
    public var isServerMuted: Bool
    public var isServerDeafened: Bool
    public var talkingState: MumboTalkingState
    public var isSelf: Bool
    public var isLocalMuted: Bool
    public var localVolume: Double
    public var audioLevel: Float
    public var attributes: [String: String]?
    public var isHidden: Bool?
    public var isAgent: Bool?
    public var isRecorder: Bool?
    public var isPrioritySpeaker: Bool

    /// Enforces NeoMumble's hard-mute speaking rule: any self, local, or server
    /// mute/deafen state suppresses the talking highlight animation.
    public var effectiveIsTalking: Bool {
        talkingState == .talking
            && !isLocalMuted
            && !isMuted
            && !isDeafened
            && !isServerMuted
            && !isServerDeafened
    }

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case channelID = "channel_id"
        case isMuted = "is_muted"
        case isDeafened = "is_deafened"
        case isServerMuted = "server_muted"
        case isServerDeafened = "server_deafened"
        case talkingState = "talking_state"
        case isSelf = "is_self"
        case isLocalMuted = "is_local_muted"
        case localVolume = "local_volume"
        case audioLevel = "audio_level"
        case attributes
        case isHidden = "is_hidden"
        case isAgent = "is_agent"
        case isRecorder = "is_recorder"
        case isPrioritySpeaker = "is_priority_speaker"
        case prioritySpeaker = "priority_speaker"
    }

    public init(
        id: String,
        displayName: String,
        channelID: String,
        isMuted: Bool = false,
        isDeafened: Bool = false,
        isServerMuted: Bool = false,
        isServerDeafened: Bool = false,
        talkingState: MumboTalkingState = .passive,
        isSelf: Bool = false,
        isLocalMuted: Bool = false,
        localVolume: Double = 1.0,
        audioLevel: Float = 0.0,
        attributes: [String: String]? = nil,
        isHidden: Bool? = nil,
        isAgent: Bool? = nil,
        isRecorder: Bool? = nil,
        isPrioritySpeaker: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.channelID = channelID
        self.isServerDeafened = isServerDeafened
        self.isServerMuted = isServerMuted || isServerDeafened
        self.isDeafened = isDeafened || isServerDeafened
        self.isMuted = isMuted || self.isDeafened || self.isServerMuted
        self.talkingState = talkingState
        self.isSelf = isSelf
        self.isLocalMuted = isLocalMuted
        self.localVolume = localVolume
        self.audioLevel = audioLevel
        self.attributes = attributes
        self.isHidden = isHidden
        self.isAgent = isAgent
        self.isRecorder = isRecorder
        self.isPrioritySpeaker = isPrioritySpeaker ?? MumboPrioritySpeakerAttribute.parse(attributes?[MumboPrioritySpeakerAttribute.attributeKey])
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let displayName = try container.decode(String.self, forKey: .displayName)
        let channelID = try container.decode(String.self, forKey: .channelID)
        let isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        let isDeafened = try container.decodeIfPresent(Bool.self, forKey: .isDeafened) ?? false
        let isServerMuted = try container.decodeIfPresent(Bool.self, forKey: .isServerMuted) ?? false
        let isServerDeafened = try container.decodeIfPresent(Bool.self, forKey: .isServerDeafened) ?? false
        let talkingState = try container.decodeIfPresent(MumboTalkingState.self, forKey: .talkingState) ?? .passive
        let isSelf = try container.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        let isLocalMuted = try container.decodeIfPresent(Bool.self, forKey: .isLocalMuted) ?? false
        let localVolume = try container.decodeIfPresent(Double.self, forKey: .localVolume) ?? 1.0
        let audioLevel = try container.decodeIfPresent(Float.self, forKey: .audioLevel) ?? 0.0
        let attributes = try container.decodeIfPresent([String: String].self, forKey: .attributes)
        let isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden)
        let isAgent = try container.decodeIfPresent(Bool.self, forKey: .isAgent)
        let isRecorder = try container.decodeIfPresent(Bool.self, forKey: .isRecorder)
        let explicitPriority = try container.decodeIfPresent(Bool.self, forKey: .isPrioritySpeaker)
            ?? container.decodeIfPresent(Bool.self, forKey: .prioritySpeaker)
        self.init(
            id: id,
            displayName: displayName,
            channelID: channelID,
            isMuted: isMuted,
            isDeafened: isDeafened,
            isServerMuted: isServerMuted,
            isServerDeafened: isServerDeafened,
            talkingState: talkingState,
            isSelf: isSelf,
            isLocalMuted: isLocalMuted,
            localVolume: localVolume,
            audioLevel: audioLevel,
            attributes: attributes,
            isHidden: isHidden,
            isAgent: isAgent,
            isRecorder: isRecorder,
            isPrioritySpeaker: explicitPriority
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(channelID, forKey: .channelID)
        try container.encode(isMuted, forKey: .isMuted)
        try container.encode(isDeafened, forKey: .isDeafened)
        if isServerMuted {
            try container.encode(true, forKey: .isServerMuted)
        }
        if isServerDeafened {
            try container.encode(true, forKey: .isServerDeafened)
        }
        try container.encode(talkingState, forKey: .talkingState)
        try container.encode(isSelf, forKey: .isSelf)
        try container.encode(isLocalMuted, forKey: .isLocalMuted)
        try container.encode(localVolume, forKey: .localVolume)
        try container.encode(audioLevel, forKey: .audioLevel)
        try container.encodeIfPresent(attributes, forKey: .attributes)
        try container.encodeIfPresent(isHidden, forKey: .isHidden)
        try container.encodeIfPresent(isAgent, forKey: .isAgent)
        try container.encodeIfPresent(isRecorder, forKey: .isRecorder)
        // Omit default `false` so legacy/MCP consumers see unchanged minimal payload shape.
        if isPrioritySpeaker {
            try container.encode(true, forKey: .isPrioritySpeaker)
        }
    }
}

public struct MumboRoomMetadata: Codable, Equatable, Sendable {
    public let roomName: String
    public let metadata: String

    enum CodingKeys: String, CodingKey {
        case roomName = "room_name"
        case metadata
    }

    public init(roomName: String, metadata: String) {
        self.roomName = roomName
        self.metadata = metadata
    }
}

public struct MumboSubscriptionUpdateRequest: Codable, Equatable, Sendable {
    public let trackSIDs: [String]
    public let subscribe: Bool
    public let reason: String

    enum CodingKeys: String, CodingKey {
        case trackSIDs = "track_sids"
        case subscribe
        case reason
    }

    public init(trackSIDs: [String], subscribe: Bool, reason: String = "") {
        self.trackSIDs = trackSIDs
        self.subscribe = subscribe
        self.reason = reason
    }
}

// MARK: - Application-Layer SFrame E2EE Models (aligned with protocol/openapi.yaml)

/// Application-layer SFrame encryption policy mode for a channel.
/// Mirrors `E2EEMode` in `protocol/openapi.yaml`.
public enum E2EEMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none = "none"
    case sframeSharedKey = "sframe_shared_key"
    case sframeRatchet = "sframe_ratchet"
}

/// Client-side SFrame E2EE runtime state exposed across `VoiceTransport`.
public enum MumboE2EEState: String, Codable, CaseIterable, Equatable, Sendable {
    case disabled
    case active
    case keyMismatch = "key_mismatch"
    case error
}

/// Redacted UI-safe snapshot of SFrame E2EE status for a session.
/// Strictly excludes raw key bytes, passphrases, ephemeral private keys, and safety numbers.
public struct MumboE2EEStatus: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let enabled: Bool
    public let state: MumboE2EEState
    public let mode: E2EEMode
    public let kdf: MumboE2EEKDF
    public let keyIndex: Int32
    public let epoch: UInt64
    public let epochID: String?
    public let forwardSecrecyFingerprint: String?
    public let peerCount: Int
    public let lastRotationReason: E2EEKeyEnvelope.RotationReason?
    public let errorCode: String?
    public let error: String?

    public static let disabled = MumboE2EEStatus(
        enabled: false,
        state: .disabled,
        mode: .none,
        kdf: .hkdf,
        keyIndex: 0,
        epoch: 0,
        epochID: nil,
        forwardSecrecyFingerprint: nil,
        peerCount: 0,
        lastRotationReason: nil,
        errorCode: nil,
        error: nil
    )

    public init(
        enabled: Bool,
        state: MumboE2EEState,
        mode: E2EEMode,
        kdf: MumboE2EEKDF = .pbkdf2,
        keyIndex: Int32 = 0,
        epoch: UInt64 = 0,
        epochID: String? = nil,
        forwardSecrecyFingerprint: String? = nil,
        peerCount: Int = 0,
        lastRotationReason: E2EEKeyEnvelope.RotationReason? = nil,
        errorCode: String? = nil,
        error: String? = nil
    ) {
        self.enabled = enabled
        self.state = state
        self.mode = enabled ? (mode == .none ? .sframeSharedKey : mode) : .none
        self.kdf = kdf
        self.keyIndex = keyIndex
        self.epoch = epoch
        self.epochID = epochID
        self.forwardSecrecyFingerprint = forwardSecrecyFingerprint
        self.peerCount = max(0, peerCount)
        self.lastRotationReason = lastRotationReason
        self.errorCode = errorCode
        self.error = error
    }

    public var description: String {
        "MumboE2EEStatus(enabled: \(enabled), state: \(state.rawValue), mode: \(mode.rawValue), kdf: \(kdf.rawValue), keyIndex: \(keyIndex), epoch: \(epoch), epochID: \(epochID ?? "none"), fingerprint: \(forwardSecrecyFingerprint ?? "none"), peers: \(peerCount), reason: \(lastRotationReason?.rawValue ?? "none"), errorCode: \(errorCode ?? "none"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "enabled": enabled,
                "state": state.rawValue,
                "mode": mode.rawValue,
                "kdf": kdf.rawValue,
                "keyIndex": keyIndex,
                "epoch": epoch,
                "epochID": epochID ?? "",
                "forwardSecrecyFingerprint": forwardSecrecyFingerprint ?? "",
                "peerCount": peerCount,
                "lastRotationReason": lastRotationReason?.rawValue ?? "",
                "errorCode": errorCode ?? "",
                "error": error ?? ""
            ],
            displayStyle: .struct
        )
    }
}

/// Maps server 409 fail-closed E2EE policy conflict codes to clear, redacted messages.
public enum MumboE2EEPolicyError {
    public static let incompatibleGrantCode = "e2ee_incompatible_grant"
    public static let agentForbiddenCode = "e2ee_agent_forbidden"
    public static let recordingForbiddenCode = "e2ee_recording_forbidden"

    public static let allConflictCodes: Set<String> = [
        incompatibleGrantCode,
        agentForbiddenCode,
        recordingForbiddenCode
    ]

    public static func message(forCode code: String, fallback: String? = nil) -> String? {
        switch code {
        case incompatibleGrantCode:
            return "Privileged agent or recorder tokens cannot join an E2EE-enabled channel (409 \(incompatibleGrantCode))."
        case agentForbiddenCode:
            return "Agent dispatch is forbidden on E2EE-enabled channels (409 \(agentForbiddenCode))."
        case recordingForbiddenCode:
            return "Egress recording is forbidden on E2EE-enabled channels (409 \(recordingForbiddenCode))."
        default:
            return fallback
        }
    }
}

/// Tracks progress for an outgoing or incoming Byte Stream transfer.
public struct MumboByteTransferProgress: Identifiable, Equatable, Sendable {
    public enum Direction: String, Codable, Equatable, Sendable {
        case send
        case receive
    }

    public enum State: Equatable, Sendable {
        case inProgress
        case completed
        case failed(String)
    }

    public let id: String
    public let topic: String
    public let name: String
    public let direction: Direction
    public var bytesTransferred: Int
    public let totalBytes: Int
    public var state: State
    public var updatedAt: Date

    public var fraction: Double {
        if state == .completed { return 1.0 }
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
    }

    public init(
        id: String,
        topic: String,
        name: String,
        direction: Direction,
        bytesTransferred: Int,
        totalBytes: Int,
        state: State = .inProgress,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.topic = topic
        self.name = name
        self.direction = direction
        self.bytesTransferred = max(0, bytesTransferred)
        self.totalBytes = max(0, totalBytes)
        self.state = state
        self.updatedAt = updatedAt
    }
}

/// Pending cross-server `mumbo://` deep-link switch awaiting explicit user confirmation.
public struct MumboPendingDeepLinkSwitch: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let currentServerURL: String
    public let target: MumboDeepLink

    public init(
        id: UUID = UUID(),
        currentServerURL: String,
        target: MumboDeepLink
    ) {
        self.id = id
        self.currentServerURL = currentServerURL
        self.target = target
    }
}

/// Key derivation algorithm aligned with LiveKit SDK `KeyDerivationAlgorithm`.
public enum MumboE2EEKDF: String, Codable, CaseIterable, Equatable, Sendable {
    case pbkdf2
    case hkdf
}

/// Symmetric AES-GCM key size aligned with LiveKit SDK `KeySize`.
public enum MumboE2EEKeySize: Int, Codable, CaseIterable, Equatable, Sendable {
    case bits128 = 128
    case bits256 = 256

    public var byteCount: Int {
        rawValue / 8
    }
}

/// Non-secret configuration governing client-side SFrame E2EE behavior.
/// Constants are aligned with Rust `mumbo-voice` (`E2eeConfig`) and LiveKit SDKs.
public struct MumboE2EEConfiguration: Equatable, Sendable {
    public static let defaultRatchetSalt: String = "LKFrameEncryptionKey"
    public static let defaultKeyRingSize: Int32 = 16
    public static let defaultRatchetWindowSize: Int32 = 16
    public static let defaultEpochTTLSeconds: TimeInterval = 300

    public let enabled: Bool
    public let mode: E2EEMode
    public let ratchetSalt: String
    public let keyRingSize: Int32
    public let ratchetWindowSize: Int32
    public let discardFrameWhenCryptorNotReady: Bool
    public let keyDerivationAlgorithm: MumboE2EEKDF
    public let keySize: MumboE2EEKeySize
    public let failureTolerance: Int32
    public let sharedKeyMode: Bool
    public let epochTTLSeconds: TimeInterval

    public static let disabled = MumboE2EEConfiguration(
        enabled: false,
        mode: .none,
        ratchetSalt: defaultRatchetSalt,
        keyRingSize: defaultKeyRingSize,
        ratchetWindowSize: 0,
        discardFrameWhenCryptorNotReady: true,
        keyDerivationAlgorithm: .hkdf,
        keySize: .bits256,
        failureTolerance: -1,
        sharedKeyMode: true,
        epochTTLSeconds: defaultEpochTTLSeconds
    )

    public init(
        enabled: Bool,
        mode: E2EEMode,
        ratchetSalt: String = defaultRatchetSalt,
        keyRingSize: Int32 = defaultKeyRingSize,
        ratchetWindowSize: Int32 = 0,
        discardFrameWhenCryptorNotReady: Bool = true,
        keyDerivationAlgorithm: MumboE2EEKDF = .hkdf,
        keySize: MumboE2EEKeySize = .bits256,
        failureTolerance: Int32 = -1,
        sharedKeyMode: Bool = true,
        epochTTLSeconds: TimeInterval = defaultEpochTTLSeconds
    ) {
        self.enabled = enabled
        self.mode = mode
        let trimmedSalt = ratchetSalt.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ratchetSalt = trimmedSalt.isEmpty ? Self.defaultRatchetSalt : trimmedSalt
        self.keyRingSize = max(1, keyRingSize)
        self.ratchetWindowSize = max(0, ratchetWindowSize)
        self.discardFrameWhenCryptorNotReady = discardFrameWhenCryptorNotReady
        self.keyDerivationAlgorithm = keyDerivationAlgorithm
        self.keySize = keySize
        self.failureTolerance = failureTolerance
        self.sharedKeyMode = sharedKeyMode
        self.epochTTLSeconds = (epochTTLSeconds.isFinite && epochTTLSeconds >= 10)
            ? epochTTLSeconds
            : Self.defaultEpochTTLSeconds
    }

    public static func forMode(
        _ mode: E2EEMode,
        keySize: MumboE2EEKeySize = .bits256,
        sharedKeyMode: Bool = true,
        epochTTLSeconds: TimeInterval = defaultEpochTTLSeconds
    ) -> MumboE2EEConfiguration {
        switch mode {
        case .none:
            return .disabled
        case .sframeSharedKey:
            return MumboE2EEConfiguration(
                enabled: true,
                mode: .sframeSharedKey,
                ratchetSalt: defaultRatchetSalt,
                keyRingSize: defaultKeyRingSize,
                ratchetWindowSize: 0,
                discardFrameWhenCryptorNotReady: true,
                keyDerivationAlgorithm: .pbkdf2,
                keySize: keySize,
                failureTolerance: -1,
                sharedKeyMode: sharedKeyMode,
                epochTTLSeconds: epochTTLSeconds
            )
        case .sframeRatchet:
            return MumboE2EEConfiguration(
                enabled: true,
                mode: .sframeRatchet,
                ratchetSalt: defaultRatchetSalt,
                keyRingSize: defaultKeyRingSize,
                ratchetWindowSize: defaultRatchetWindowSize,
                discardFrameWhenCryptorNotReady: true,
                keyDerivationAlgorithm: .hkdf,
                keySize: keySize,
                failureTolerance: -1,
                sharedKeyMode: sharedKeyMode,
                epochTTLSeconds: epochTTLSeconds
            )
        }
    }

    public var minimumKeyByteCount: Int {
        keyDerivationAlgorithm == .pbkdf2
            ? MumboE2EEKeyMaterial.minimumKeyByteCount
            : keySize.byteCount
    }

    /// Normalizes `(enabled, mode)` consistently with the server's `NormalizeE2EEPolicy`.
    public func normalized() -> MumboE2EEConfiguration {
        guard enabled else { return .disabled }
        let resolvedMode: E2EEMode = (mode == .none) ? .sframeSharedKey : mode
        return MumboE2EEConfiguration(
            enabled: true,
            mode: resolvedMode,
            ratchetSalt: ratchetSalt,
            keyRingSize: max(1, keyRingSize),
            ratchetWindowSize: max(0, ratchetWindowSize),
            discardFrameWhenCryptorNotReady: discardFrameWhenCryptorNotReady,
            keyDerivationAlgorithm: keyDerivationAlgorithm,
            keySize: keySize,
            failureTolerance: failureTolerance,
            sharedKeyMode: sharedKeyMode,
            epochTTLSeconds: epochTTLSeconds
        )
    }
}

/// Errors surfaced by E2EE configuration, rotation, ratcheting, and envelope sealing/opening.
/// Error descriptions never contain plaintext keys, passphrases, or safety numbers.
public enum MumboE2EEError: Error, LocalizedError, Equatable, Sendable {
    case notEnabled
    case notConnected
    case missingKeyMaterial
    case keyZeroized
    case invalidKeyLength(expectedMinimum: Int, actual: Int)
    case unsupportedMode(E2EEMode)
    case keyRotationFailed(String)
    case randomGenerationFailed(Int32)
    case configurationMismatch(String)
    case invalidEnvelope(String)
    case decryptionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notEnabled:
            return "E2EE is not enabled for the current session"
        case .notConnected:
            return "Not connected to an active voice room"
        case .missingKeyMaterial:
            return "E2EE key material has not been configured"
        case .keyZeroized:
            return "E2EE key material has already been zeroized"
        case let .invalidKeyLength(expectedMinimum, actual):
            return "E2EE key length \(actual) bytes is below minimum \(expectedMinimum) bytes"
        case let .unsupportedMode(mode):
            return "Unsupported E2EE mode: \(mode.rawValue)"
        case let .keyRotationFailed(reason):
            return "E2EE key rotation failed: \(reason)"
        case let .randomGenerationFailed(status):
            return "CSPRNG key generation failed with OSStatus \(status)"
        case let .configurationMismatch(reason):
            return "E2EE configuration mismatch: \(reason)"
        case let .invalidEnvelope(reason):
            return "Invalid E2EE key envelope: \(reason)"
        case let .decryptionFailed(reason):
            return "E2EE decryption failed: \(reason)"
        }
    }
}

/// Opaque client-to-client E2EE key distribution envelope aligned with `protocol/openapi.yaml`.
/// `description` and `debugDescription` strictly redact cryptographic payload fields.
public struct E2EEKeyEnvelope: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let currentVersion = 1

    public enum RotationReason: String, Codable, CaseIterable, Equatable, Sendable {
        case initial
        case participantJoined = "participant_joined"
        case participantLeft = "participant_left"
        case ttlExpired = "ttl_expired"
        case manual
        case recovery
    }

    public let version: Int
    public let keyIndex: Int32
    public let epoch: UInt64?
    public let epochID: String?
    public let mode: E2EEMode
    public let rotationReason: RotationReason?
    public let senderIdentity: String
    public let recipientIdentity: String?
    public let senderPublicKeyB64: String?
    public let ciphertextB64: String
    public let nonceB64: String?
    public let keyFingerprint: String?
    public let issuedAt: String?

    enum CodingKeys: String, CodingKey {
        case version
        case keyIndex = "key_index"
        case epoch
        case epochID = "epoch_id"
        case mode
        case rotationReason = "rotation_reason"
        case senderIdentity = "sender_identity"
        case recipientIdentity = "recipient_identity"
        case senderPublicKeyB64 = "sender_public_key_b64"
        case ciphertextB64 = "ciphertext_b64"
        case nonceB64 = "nonce_b64"
        case keyFingerprint = "key_fingerprint"
        case issuedAt = "issued_at"
    }

    public init(
        version: Int = currentVersion,
        keyIndex: Int32,
        epoch: UInt64? = nil,
        epochID: String? = nil,
        mode: E2EEMode,
        rotationReason: RotationReason? = nil,
        senderIdentity: String,
        recipientIdentity: String? = nil,
        senderPublicKeyB64: String? = nil,
        ciphertextB64: String,
        nonceB64: String? = nil,
        keyFingerprint: String? = nil,
        issuedAt: String? = nil
    ) {
        self.version = version
        self.keyIndex = keyIndex
        self.epoch = epoch
        self.epochID = epochID
        self.mode = mode
        self.rotationReason = rotationReason
        self.senderIdentity = senderIdentity
        self.recipientIdentity = recipientIdentity
        self.senderPublicKeyB64 = senderPublicKeyB64
        self.ciphertextB64 = ciphertextB64
        self.nonceB64 = nonceB64
        self.keyFingerprint = keyFingerprint
        self.issuedAt = issuedAt
    }

    public var description: String {
        "E2EEKeyEnvelope(version: \(version), keyIndex: \(keyIndex), epoch: \(epoch.map(String.init) ?? "none"), epochID: \(epochID ?? "none"), mode: \(mode.rawValue), reason: \(rotationReason?.rawValue ?? "none"), senderIdentity: \(senderIdentity), recipientIdentity: \(recipientIdentity ?? "broadcast"), ciphertext: <redacted>, nonce: <redacted>, senderPublicKey: <redacted>)"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "version": version,
                "keyIndex": keyIndex,
                "epoch": epoch ?? 0,
                "epochID": epochID ?? "",
                "mode": mode.rawValue,
                "rotationReason": rotationReason?.rawValue ?? "",
                "senderIdentity": senderIdentity,
                "recipientIdentity": recipientIdentity ?? "",
                "ciphertextB64": "<redacted>",
                "nonceB64": "<redacted>",
                "senderPublicKeyB64": "<redacted>"
            ],
            displayStyle: .struct
        )
    }
}

/// Non-secret metadata emitted when an SFrame key rotates or ratchets forward.
/// Never carries raw key bytes, passphrases, or safety numbers.
public struct MumboE2EEKeyRotationEvent: Equatable, Sendable {
    public let keyIndex: Int32
    public let epoch: UInt64
    public let epochID: String?
    public let mode: E2EEMode
    public let reason: E2EEKeyEnvelope.RotationReason?
    public let participantIdentity: String?
    public let forwardSecrecyFingerprint: String?
    public let rotatedAt: Date

    public init(
        keyIndex: Int32,
        epoch: UInt64,
        epochID: String? = nil,
        mode: E2EEMode,
        reason: E2EEKeyEnvelope.RotationReason? = nil,
        participantIdentity: String? = nil,
        forwardSecrecyFingerprint: String? = nil,
        rotatedAt: Date = Date()
    ) {
        self.keyIndex = keyIndex
        self.epoch = epoch
        self.epochID = epochID
        self.mode = mode
        self.reason = reason
        self.participantIdentity = participantIdentity
        self.forwardSecrecyFingerprint = forwardSecrecyFingerprint
        self.rotatedAt = rotatedAt
    }
}

/// Sanitized event reported when an incoming SFrame media frame or data payload cannot be decrypted.
public struct MumboE2EEDecryptionFailureEvent: Equatable, Sendable {
    public enum Source: String, Codable, Equatable, Sendable {
        case media
        case dataChannel = "data_channel"
        case dataTrack = "data_track"
    }

    public let participantIdentity: String?
    public let trackSID: String?
    public let source: Source
    public let reason: String
    public let occurredAt: Date

    public init(
        participantIdentity: String? = nil,
        trackSID: String? = nil,
        source: Source,
        reason: String,
        occurredAt: Date = Date()
    ) {
        self.participantIdentity = participantIdentity
        self.trackSID = trackSID
        self.source = source
        self.reason = reason
        self.occurredAt = occurredAt
    }
}

/// In-memory SFrame key material container supporting forward-secrecy HKDF-SHA256 ratcheting
/// and deterministic zeroization via `memset_s` on explicit clear and `deinit`.
///
/// Key bytes are strictly redacted in `description`, `debugDescription`, and `customMirror`.
public final class MumboE2EEKeyMaterial: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let minimumKeyByteCount = 16
    public static let defaultKeyByteCount = 32
    public static let defaultRatchetSalt = Data(MumboE2EEConfiguration.defaultRatchetSalt.utf8)

    private let lock = NSLock()
    private var storage: [UInt8]
    private var _keyIndex: Int32
    private var _epoch: UInt64
    private var _isZeroized: Bool

    public let mode: E2EEMode
    public let keyRingSize: Int32

    public var keyIndex: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _keyIndex
    }

    public var epoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _epoch
    }

    public var isZeroized: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isZeroized
    }

    public var keyByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    public init(
        keyBytes: [UInt8],
        keyIndex: Int32 = 0,
        epoch: UInt64 = 0,
        mode: E2EEMode = .sframeSharedKey,
        keyRingSize: Int32 = MumboE2EEConfiguration.defaultKeyRingSize
    ) throws {
        guard keyBytes.count >= Self.minimumKeyByteCount else {
            throw MumboE2EEError.invalidKeyLength(expectedMinimum: Self.minimumKeyByteCount, actual: keyBytes.count)
        }
        let ringSize = max(1, keyRingSize)
        self.mode = mode
        self.keyRingSize = ringSize
        self.storage = keyBytes
        self._keyIndex = Self.normalizedIndex(keyIndex, ringSize: ringSize)
        self._epoch = epoch
        self._isZeroized = false
    }

    public convenience init(
        keyData: Data,
        keyIndex: Int32 = 0,
        epoch: UInt64 = 0,
        mode: E2EEMode = .sframeSharedKey,
        keyRingSize: Int32 = MumboE2EEConfiguration.defaultKeyRingSize
    ) throws {
        try self.init(
            keyBytes: [UInt8](keyData),
            keyIndex: keyIndex,
            epoch: epoch,
            mode: mode,
            keyRingSize: keyRingSize
        )
    }

    deinit {
        zeroize()
    }

    /// Generates cryptographically secure random key bytes using the OS CSPRNG.
    public static func generateRandomKeyBytes(byteCount: Int = defaultKeyByteCount) throws -> [UInt8] {
        guard byteCount >= minimumKeyByteCount else {
            throw MumboE2EEError.invalidKeyLength(expectedMinimum: minimumKeyByteCount, actual: byteCount)
        }
        var bytes = [UInt8](repeating: 0, count: byteCount)
        #if canImport(Security)
        let status = bytes.withUnsafeMutableBytes { buffer -> Int32 in
            guard let baseAddress = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, byteCount, baseAddress)
        }
        guard status == errSecSuccess else {
            secureZero(&bytes)
            throw MumboE2EEError.randomGenerationFailed(status)
        }
        return bytes
        #else
        var generator = SystemRandomNumberGenerator()
        for idx in bytes.indices {
            bytes[idx] = UInt8.random(in: .min ... .max, using: &generator)
        }
        return bytes
        #endif
    }

    /// Creates a new key material instance backed by OS CSPRNG bytes.
    public static func generate(
        byteCount: Int = defaultKeyByteCount,
        keyIndex: Int32 = 0,
        epoch: UInt64 = 0,
        mode: E2EEMode = .sframeSharedKey,
        keyRingSize: Int32 = MumboE2EEConfiguration.defaultKeyRingSize
    ) throws -> MumboE2EEKeyMaterial {
        var bytes = try generateRandomKeyBytes(byteCount: byteCount)
        defer { secureZero(&bytes) }
        return try MumboE2EEKeyMaterial(
            keyBytes: bytes,
            keyIndex: keyIndex,
            epoch: epoch,
            mode: mode,
            keyRingSize: keyRingSize
        )
    }

    /// Returns a copy of the active key bytes, or `nil` if the material has been zeroized.
    /// Callers should zeroize returned copies with `Data.resetBytes(in:)` promptly after use.
    public func copyKeyData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !_isZeroized, !storage.isEmpty else { return nil }
        return Data(storage)
    }

    /// Grants scoped read-only access to the active key bytes without allocating a persistent copy.
    public func withKeyBytes<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) throws -> R {
        lock.lock()
        defer { lock.unlock() }
        guard !_isZeroized, !storage.isEmpty else {
            throw MumboE2EEError.keyZeroized
        }
        return try storage.withUnsafeBufferPointer(body)
    }

    /// Replaces the stored key bytes, zeroizing the previous key in place, and advances the epoch.
    @discardableResult
    public func replaceKey(
        with newBytes: [UInt8],
        keyIndex nextIndex: Int32? = nil,
        expectedMinimumLength: Int = minimumKeyByteCount
    ) throws -> (keyIndex: Int32, epoch: UInt64) {
        let minLength = max(Self.minimumKeyByteCount, expectedMinimumLength)
        guard newBytes.count >= minLength else {
            throw MumboE2EEError.invalidKeyLength(expectedMinimum: minLength, actual: newBytes.count)
        }
        lock.lock()
        defer { lock.unlock() }
        Self.secureZero(&storage)
        storage = newBytes
        _keyIndex = Self.normalizedIndex(nextIndex ?? (_keyIndex &+ 1), ringSize: keyRingSize)
        _epoch &+= 1
        _isZeroized = false
        return (_keyIndex, _epoch)
    }

    /// Advances the key forward one epoch via HKDF-SHA256 and zeroizes the previous epoch key
    /// so compromise of the new key cannot decrypt past epochs (Forward Secrecy).
    @discardableResult
    public func ratchetForward(
        salt: Data = defaultRatchetSalt,
        info: Data? = nil,
        outputByteCount: Int? = nil
    ) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard !_isZeroized, !storage.isEmpty else {
            throw MumboE2EEError.keyZeroized
        }
        let targetLength = max(Self.minimumKeyByteCount, outputByteCount ?? storage.count)
        let nextEpoch = _epoch &+ 1
        let effectiveInfo = info ?? Data("mumbo-e2ee-epoch-\(nextEpoch)-index-\(_keyIndex)".utf8)

        #if canImport(CryptoKit)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: storage),
            salt: salt,
            info: effectiveInfo,
            outputByteCount: targetLength
        )
        var nextBytes = derived.withUnsafeBytes { Array($0) }
        defer { Self.secureZero(&nextBytes) }
        Self.secureZero(&storage)
        storage = nextBytes
        _epoch = nextEpoch
        return nextEpoch
        #else
        throw MumboE2EEError.keyRotationFailed("CryptoKit unavailable on this platform")
        #endif
    }

    /// Deterministically wipes in-memory key bytes and prevents further use.
    public func zeroize() {
        lock.lock()
        defer { lock.unlock() }
        Self.secureZero(&storage)
        storage.removeAll(keepingCapacity: false)
        _isZeroized = true
    }

    public static func normalizedIndex(_ index: Int32, ringSize: Int32) -> Int32 {
        let size = max(1, ringSize)
        let rem = index % size
        return rem >= 0 ? rem : rem + size
    }

    public static func secureZero(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        #if canImport(Darwin)
        bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress, buffer.count > 0 else { return }
            _ = memset_s(baseAddress, buffer.count, 0, buffer.count)
        }
        #else
        bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            baseAddress.initializeMemory(as: UInt8.self, repeating: 0, count: buffer.count)
        }
        #endif
    }

    public static func secureZero(_ data: inout Data) {
        guard !data.isEmpty else { return }
        #if canImport(Darwin)
        data.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress, buffer.count > 0 else { return }
            _ = memset_s(baseAddress, buffer.count, 0, buffer.count)
        }
        #else
        data.resetBytes(in: data.startIndex..<data.endIndex)
        #endif
    }

    public var description: String {
        "MumboE2EEKeyMaterial(mode: \(mode.rawValue), keyIndex: \(keyIndex), epoch: \(epoch), key: <redacted>, zeroized: \(isZeroized))"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "mode": mode.rawValue,
                "keyIndex": keyIndex,
                "epoch": epoch,
                "keyRingSize": keyRingSize,
                "isZeroized": isZeroized,
                "key": "<redacted>"
            ],
            displayStyle: .class
        )
    }
}

/// Formats symmetric, order-independent verification safety numbers from participant identities
/// and public keys using SHA-512. Never logs inputs or outputs.
public enum MumboE2EESafetyNumber {
    public static let groupCount = 12
    public static let digitsPerGroup = 5

    public static func format(fingerprint: Data) -> String {
        let bytes = [UInt8](fingerprint)
        guard !bytes.isEmpty else { return "" }
        var groups: [String] = []
        groups.reserveCapacity(groupCount)
        for groupIndex in 0..<groupCount {
            let start = (groupIndex * 5) % bytes.count
            var value: UInt64 = 0
            for offset in 0..<5 {
                value = (value << 8) | UInt64(bytes[(start + offset) % bytes.count])
            }
            let chunk = value % 100_000
            groups.append(String(format: "%05llu", chunk))
        }
        return groups.joined(separator: " ")
    }

    public static func compute(
        localIdentity: String,
        remoteIdentity: String,
        localPublicKey: Data,
        remotePublicKey: Data
    ) -> String {
        let pairA = (identity: localIdentity, key: localPublicKey)
        let pairB = (identity: remoteIdentity, key: remotePublicKey)
        let ordered: [(identity: String, key: Data)]
        if pairA.identity != pairB.identity {
            ordered = pairA.identity < pairB.identity ? [pairA, pairB] : [pairB, pairA]
        } else {
            ordered = pairA.key.lexicographicallyPrecedes(pairB.key) ? [pairA, pairB] : [pairB, pairA]
        }

        var material = Data("mumbo-safety-number-v1\0".utf8)
        for entry in ordered {
            let idData = Data(entry.identity.utf8)
            var idLen = UInt32(idData.count).bigEndian
            material.append(Data(bytes: &idLen, count: MemoryLayout<UInt32>.size))
            material.append(idData)
            var keyLen = UInt32(entry.key.count).bigEndian
            material.append(Data(bytes: &keyLen, count: MemoryLayout<UInt32>.size))
            material.append(entry.key)
        }

        #if canImport(CryptoKit)
        let digest = Data(SHA512.hash(data: material))
        return format(fingerprint: digest)
        #else
        // Fail closed rather than formatting unhashed identity/key bytes.
        return ""
        #endif
    }
}

#if canImport(CryptoKit)
/// Ephemeral X25519 + HKDF-SHA256 + AES-GCM helper for sealing and opening opaque
/// `E2EEKeyEnvelope` payloads between clients without exposing plaintext keys to the SFU or server.
public enum MumboE2EEKeyExchange {
    private static let envelopeSalt = Data("mumbo-e2ee-envelope-v1".utf8)

    public static func generateEphemeralKeyPair() -> Curve25519.KeyAgreement.PrivateKey {
        Curve25519.KeyAgreement.PrivateKey()
    }

    public static func sealEnvelope(
        keyMaterial: MumboE2EEKeyMaterial,
        senderIdentity: String,
        recipientIdentity: String,
        senderPrivateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(),
        recipientPublicKey: Curve25519.KeyAgreement.PublicKey,
        epoch: UInt64? = nil,
        epochID: String? = nil,
        rotationReason: E2EEKeyEnvelope.RotationReason? = nil,
        keyFingerprint: String? = nil,
        issuedAt: String? = nil
    ) throws -> E2EEKeyEnvelope {
        let senderID = senderIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipientID = recipientIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !senderID.isEmpty, !recipientID.isEmpty else {
            throw MumboE2EEError.invalidEnvelope("sender and recipient identities are required")
        }
        guard var plaintext = keyMaterial.copyKeyData() else {
            throw MumboE2EEError.keyZeroized
        }
        defer { MumboE2EEKeyMaterial.secureZero(&plaintext) }

        let keyIndex = keyMaterial.keyIndex
        let mode = keyMaterial.mode
        let sharedSecret = try senderPrivateKey.sharedSecretFromKeyAgreement(with: recipientPublicKey)
        let info = envelopeInfo(mode: mode, keyIndex: keyIndex, senderIdentity: senderID, recipientIdentity: recipientID)
        let sealingKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: envelopeSalt,
            sharedInfo: info,
            outputByteCount: 32
        )
        let sealedBox = try AES.GCM.seal(plaintext, using: sealingKey)
        let ciphertextWithTag = sealedBox.ciphertext + sealedBox.tag
        return E2EEKeyEnvelope(
            version: E2EEKeyEnvelope.currentVersion,
            keyIndex: keyIndex,
            epoch: epoch ?? keyMaterial.epoch,
            epochID: epochID,
            mode: mode,
            rotationReason: rotationReason,
            senderIdentity: senderID,
            recipientIdentity: recipientID,
            senderPublicKeyB64: senderPrivateKey.publicKey.rawRepresentation.base64EncodedString(),
            ciphertextB64: ciphertextWithTag.base64EncodedString(),
            nonceB64: Data(sealedBox.nonce).base64EncodedString(),
            keyFingerprint: keyFingerprint,
            issuedAt: issuedAt
        )
    }

    public static func openEnvelope(
        _ envelope: E2EEKeyEnvelope,
        recipientIdentity: String,
        recipientPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        epoch: UInt64 = 0,
        keyRingSize: Int32 = MumboE2EEConfiguration.defaultKeyRingSize
    ) throws -> MumboE2EEKeyMaterial {
        guard envelope.version == E2EEKeyEnvelope.currentVersion else {
            throw MumboE2EEError.invalidEnvelope("unsupported envelope version \(envelope.version)")
        }
        guard let pubKeyB64 = envelope.senderPublicKeyB64,
              let senderPubKeyData = Data(base64Encoded: pubKeyB64),
              let nonceB64 = envelope.nonceB64,
              let nonceData = Data(base64Encoded: nonceB64),
              let ciphertextWithTag = Data(base64Encoded: envelope.ciphertextB64),
              ciphertextWithTag.count > 16 else {
            throw MumboE2EEError.invalidEnvelope("missing or malformed encrypted payload fields")
        }
        let targetRecipient = recipientIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        if let declaredRecipient = envelope.recipientIdentity, !declaredRecipient.isEmpty, declaredRecipient != targetRecipient {
            throw MumboE2EEError.invalidEnvelope("envelope recipient mismatch")
        }
        let senderPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderPubKeyData)
        let sharedSecret = try recipientPrivateKey.sharedSecretFromKeyAgreement(with: senderPublicKey)
        let info = envelopeInfo(
            mode: envelope.mode,
            keyIndex: envelope.keyIndex,
            senderIdentity: envelope.senderIdentity,
            recipientIdentity: envelope.recipientIdentity ?? targetRecipient
        )
        let sealingKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: envelopeSalt,
            sharedInfo: info,
            outputByteCount: 32
        )
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let ciphertext = ciphertextWithTag.dropLast(16)
        let tag = ciphertextWithTag.suffix(16)
        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        var plaintext: Data
        do {
            plaintext = try AES.GCM.open(sealedBox, using: sealingKey)
        } catch {
            throw MumboE2EEError.decryptionFailed("envelope authentication failed")
        }
        defer { MumboE2EEKeyMaterial.secureZero(&plaintext) }
        return try MumboE2EEKeyMaterial(
            keyData: plaintext,
            keyIndex: envelope.keyIndex,
            epoch: epoch,
            mode: envelope.mode,
            keyRingSize: keyRingSize
        )
    }

    private static func envelopeInfo(
        mode: E2EEMode,
        keyIndex: Int32,
        senderIdentity: String,
        recipientIdentity: String
    ) -> Data {
        Data("mumbo-e2ee|\(mode.rawValue)|\(keyIndex)|\(senderIdentity)|\(recipientIdentity)".utf8)
    }
}
#endif

/// Cross-platform Forward-Secrecy SFrame epoch derivation & verification fingerprint helpers
/// aligned byte-for-byte with Rust `mumbo-voice` (`derive_sframe_epoch_key`,
/// `compute_fs_epoch_fingerprint`, `format_fs_epoch_id`).
public enum MumboE2EEForwardSecrecy {
    public static let epochInfoPrefix = "mumbo-e2ee-epoch-"
    public static let fingerprintDomain = Data("mumbo-fs-epoch-fp-v1\0".utf8)

    public static func deriveEpochKey(
        from inputKey: Data,
        epoch: UInt64,
        keyIndex: Int32,
        ratchetSalt: Data = MumboE2EEKeyMaterial.defaultRatchetSalt,
        outputByteCount: Int = MumboE2EEKeySize.bits256.byteCount
    ) throws -> Data {
        guard inputKey.count >= MumboE2EEKeyMaterial.minimumKeyByteCount else {
            throw MumboE2EEError.invalidKeyLength(
                expectedMinimum: MumboE2EEKeyMaterial.minimumKeyByteCount,
                actual: inputKey.count
            )
        }
        guard outputByteCount == MumboE2EEKeySize.bits128.byteCount || outputByteCount == MumboE2EEKeySize.bits256.byteCount else {
            throw MumboE2EEError.invalidKeyLength(expectedMinimum: MumboE2EEKeySize.bits128.byteCount, actual: outputByteCount)
        }
        guard keyIndex >= 0 && keyIndex < 256 else {
            throw MumboE2EEError.configurationMismatch("E2EE keyIndex must be in 0..<256")
        }
        #if canImport(CryptoKit)
        let info = Data("\(epochInfoPrefix)\(epoch)-index-\(keyIndex)".utf8)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: inputKey),
            salt: ratchetSalt,
            info: info,
            outputByteCount: outputByteCount
        )
        return derived.withUnsafeBytes { Data($0) }
        #else
        throw MumboE2EEError.keyRotationFailed("CryptoKit unavailable on this platform")
        #endif
    }

    /// Computes a deterministic, order-independent SHA-256 Forward-Secrecy verification
    /// fingerprint formatted as 8 uppercase 4-hex groups (`XXXX-XXXX-...`).
    /// Never accepts or exposes raw symmetric key bytes.
    public static func computeEpochFingerprint(
        roomName: String,
        epoch: UInt64,
        keyIndex: Int32,
        participants: [(identity: String, publicKey: Data)]
    ) -> String {
        let ordered = participants.sorted { lhs, rhs in
            if lhs.identity != rhs.identity {
                return lhs.identity < rhs.identity
            }
            return lhs.publicKey.lexicographicallyPrecedes(rhs.publicKey)
        }

        var material = fingerprintDomain
        let roomData = Data(roomName.utf8)
        var roomLen = UInt32(roomData.count).bigEndian
        material.append(Data(bytes: &roomLen, count: MemoryLayout<UInt32>.size))
        material.append(roomData)

        var epochBE = epoch.bigEndian
        material.append(Data(bytes: &epochBE, count: MemoryLayout<UInt64>.size))

        var keyIndexBE = UInt32(bitPattern: keyIndex).bigEndian
        material.append(Data(bytes: &keyIndexBE, count: MemoryLayout<UInt32>.size))

        for entry in ordered {
            let idData = Data(entry.identity.utf8)
            var idLen = UInt32(idData.count).bigEndian
            material.append(Data(bytes: &idLen, count: MemoryLayout<UInt32>.size))
            material.append(idData)
            var keyLen = UInt32(entry.publicKey.count).bigEndian
            material.append(Data(bytes: &keyLen, count: MemoryLayout<UInt32>.size))
            material.append(entry.publicKey)
        }

        #if canImport(CryptoKit)
        let digest = Array(SHA256.hash(data: material))
        var groups: [String] = []
        groups.reserveCapacity(8)
        for index in stride(from: 0, to: 16, by: 2) {
            groups.append(String(format: "%02X%02X", digest[index], digest[index + 1]))
        }
        return groups.joined(separator: "-")
        #else
        return ""
        #endif
    }

    /// Formats an opaque non-secret epoch identifier (`ep-<epoch>-k<keyIndex>-<prefix>`).
    public static func formatEpochID(epoch: UInt64, keyIndex: Int32, fingerprint: String) -> String {
        let prefix = String(fingerprint.filter { $0 != "-" }.prefix(8))
        return prefix.isEmpty ? "ep-\(epoch)-k\(keyIndex)" : "ep-\(epoch)-k\(keyIndex)-\(prefix)"
    }
}

/// Output of a Forward-Secrecy epoch transition containing the newly derived in-memory
/// key material, pairwise sealed opaque envelopes for peers, and non-secret metadata.
public struct MumboE2EEEpochTransition: Sendable {
    public let keyMaterial: MumboE2EEKeyMaterial
    public let envelopes: [E2EEKeyEnvelope]
    public let event: MumboE2EEKeyRotationEvent

    public init(
        keyMaterial: MumboE2EEKeyMaterial,
        envelopes: [E2EEKeyEnvelope],
        event: MumboE2EEKeyRotationEvent
    ) {
        self.keyMaterial = keyMaterial
        self.envelopes = envelopes
        self.event = event
    }
}

/// Ephemeral X25519 + HKDF-SHA256 Forward-Secrecy epoch state machine for `sframe_ratchet`.
///
/// Security invariants:
/// - Ephemeral X25519 private keys and symmetric epoch keys live strictly in RAM (never persisted).
/// - Previous epoch keys are zeroized immediately on ratchet/rotate/reset/deinit.
/// - Every membership join, leave, TTL expiration, or recovery advances the epoch and seals
///   opaque `E2EEKeyEnvelope` payloads for peer distribution over LiveKit RPC / Byte Streams.
public final class MumboE2EEEpochController: @unchecked Sendable {
    private let lock = NSLock()
    private var roomName: String = ""
    private var localIdentity: String = ""
    private var configuration: MumboE2EEConfiguration = .disabled
    private var activeKeyMaterial: MumboE2EEKeyMaterial?
    private var peerPublicKeys: [String: Data] = [:]
    private var _epoch: UInt64 = 0
    private var _keyIndex: Int32 = 0
    private var _epochID: String?
    private var _fingerprint: String?
    private var _lastRotationReason: E2EEKeyEnvelope.RotationReason?
    private var _lastRotatedAt: Date?
    #if canImport(CryptoKit)
    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    #endif

    public init() {}

    deinit {
        reset()
    }

    public var epoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _epoch
    }

    public var keyIndex: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _keyIndex
    }

    public var epochID: String? {
        lock.lock()
        defer { lock.unlock() }
        return _epochID
    }

    public var forwardSecrecyFingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return _fingerprint
    }

    public var lastRotationReason: E2EEKeyEnvelope.RotationReason? {
        lock.lock()
        defer { lock.unlock() }
        return _lastRotationReason
    }

    public var peerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return peerPublicKeys.count
    }

    public var localPublicKeyData: Data? {
        lock.lock()
        defer { lock.unlock() }
        #if canImport(CryptoKit)
        return ephemeralPrivateKey?.publicKey.rawRepresentation
        #else
        return nil
        #endif
    }

    public var localPublicKeyB64: String? {
        localPublicKeyData?.base64EncodedString()
    }

    /// Initializes a new ephemeral X25519 session for `roomName` and `localIdentity`.
    /// When `initialKey` is supplied, installs it as the initial epoch key; otherwise leaves
    /// key material empty until configured, received via envelope, or generated via recovery.
    public func startSession(
        roomName: String,
        localIdentity: String,
        configuration: MumboE2EEConfiguration,
        initialKey: MumboE2EEKeyMaterial? = nil,
        now: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        if activeKeyMaterial === initialKey {
            activeKeyMaterial = nil
        }
        resetLocked()
        let normalized = configuration.normalized()
        self.roomName = roomName
        self.localIdentity = localIdentity
        self.configuration = normalized
        guard normalized.enabled else { return }

        #if canImport(CryptoKit)
        self.ephemeralPrivateKey = MumboE2EEKeyExchange.generateEphemeralKeyPair()
        #endif

        if let initialKey, !initialKey.isZeroized {
            self.activeKeyMaterial = initialKey
            self._epoch = initialKey.epoch
            self._keyIndex = MumboE2EEKeyMaterial.normalizedIndex(initialKey.keyIndex, ringSize: normalized.keyRingSize)
            self._lastRotationReason = .initial
            self._lastRotatedAt = now
            recomputeIdentifiersLocked()
        }
    }

    /// Updates the controller with an externally installed/rotated key without wiping the
    /// session's ephemeral X25519 keypair or peer directory.
    public func syncKeyMaterial(
        _ material: MumboE2EEKeyMaterial,
        reason: E2EEKeyEnvelope.RotationReason = .manual,
        now: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard configuration.enabled, !material.isZeroized else { return }
        if activeKeyMaterial !== material {
            activeKeyMaterial?.zeroize()
            activeKeyMaterial = material
        }
        _epoch = material.epoch
        _keyIndex = MumboE2EEKeyMaterial.normalizedIndex(material.keyIndex, ringSize: configuration.keyRingSize)
        _lastRotationReason = reason
        _lastRotatedAt = now
        recomputeIdentifiersLocked()
    }

    /// Records a peer's 32-byte X25519 ephemeral public key bound to an SFU-verified identity.
    public func registerPeerPublicKey(_ publicKeyData: Data, participantIdentity: String) throws {
        let trimmed = participantIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, publicKeyData.count == 32 else {
            throw MumboE2EEError.invalidEnvelope("peer identity and 32-byte X25519 public key are required")
        }
        #if canImport(CryptoKit)
        _ = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyData)
        #endif
        lock.lock()
        defer { lock.unlock() }
        guard trimmed != localIdentity else { return }
        peerPublicKeys[trimmed] = publicKeyData
        if activeKeyMaterial != nil {
            recomputeIdentifiersLocked()
        }
    }

    /// Ratchets the active epoch forward when a participant joins, sealing pairwise
    /// `E2EEKeyEnvelope` payloads for all peers with registered ephemeral public keys.
    public func handleParticipantJoined(
        _ participantIdentity: String,
        publicKeyData: Data? = nil,
        now: Date = Date()
    ) throws -> MumboE2EEEpochTransition {
        if let publicKeyData {
            try registerPeerPublicKey(publicKeyData, participantIdentity: participantIdentity)
        }
        return try advanceEpoch(
            reason: .participantJoined,
            mixFreshEntropy: false,
            advanceKeyIndex: false,
            now: now
        )
    }

    /// Removes the departed participant's public key, mixes fresh CSPRNG entropy into the
    /// HKDF ratchet (Post-Compromise / Backward Secrecy), advances `keyIndex`, and seals
    /// new envelopes for all remaining peers.
    public func handleParticipantLeft(
        _ participantIdentity: String,
        now: Date = Date()
    ) throws -> MumboE2EEEpochTransition {
        lock.lock()
        peerPublicKeys.removeValue(forKey: participantIdentity)
        lock.unlock()
        return try advanceEpoch(
            reason: .participantLeft,
            mixFreshEntropy: true,
            advanceKeyIndex: true,
            now: now
        )
    }

    /// Rotates the epoch key if `epochTTLSeconds` has elapsed since the last rotation.
    /// Returns `nil` if the TTL has not yet expired.
    public func rotateIfTTLExpired(now: Date = Date()) throws -> MumboE2EEEpochTransition? {
        lock.lock()
        let shouldRotate: Bool
        if configuration.enabled,
           configuration.mode == .sframeRatchet,
           let material = activeKeyMaterial,
           !material.isZeroized,
           let last = _lastRotatedAt {
            shouldRotate = now.timeIntervalSince(last) >= configuration.epochTTLSeconds
        } else {
            shouldRotate = false
        }
        lock.unlock()
        guard shouldRotate else { return nil }
        return try advanceEpoch(
            reason: .ttlExpired,
            mixFreshEntropy: false,
            advanceKeyIndex: true,
            now: now
        )
    }

    /// Recovers from a `.keyMismatch` state by generating fresh CSPRNG entropy, advancing
    /// the epoch and key ring slot, and sealing envelopes for all known peers.
    public func recoverFromKeyMismatch(now: Date = Date()) throws -> MumboE2EEEpochTransition {
        return try advanceEpoch(
            reason: .recovery,
            mixFreshEntropy: true,
            advanceKeyIndex: true,
            now: now
        )
    }

    /// Opens an incoming opaque `E2EEKeyEnvelope` from an SFU-verified sender using this
    /// session's ephemeral X25519 private key, rejects stale epochs unless `allowRecovery`
    /// is true, and installs the unwrapped epoch symmetric key.
    public func applyIncomingEnvelope(
        _ envelope: E2EEKeyEnvelope,
        verifiedSenderIdentity: String,
        allowRecovery: Bool = false,
        now: Date = Date()
    ) throws -> MumboE2EEEpochTransition {
        let sender = verifiedSenderIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty, envelope.senderIdentity == sender else {
            throw MumboE2EEError.invalidEnvelope("sender identity mismatch")
        }
        #if canImport(CryptoKit)
        lock.lock()
        defer { lock.unlock() }
        guard configuration.enabled else {
            throw MumboE2EEError.notEnabled
        }
        guard let privateKey = ephemeralPrivateKey else {
            throw MumboE2EEError.missingKeyMaterial
        }
        let incomingEpoch = envelope.epoch ?? (_epoch &+ 1)
        if !allowRecovery, activeKeyMaterial != nil, incomingEpoch < _epoch {
            throw MumboE2EEError.invalidEnvelope("stale epoch \(incomingEpoch) < active epoch \(_epoch)")
        }
        let opened = try MumboE2EEKeyExchange.openEnvelope(
            envelope,
            recipientIdentity: localIdentity,
            recipientPrivateKey: privateKey,
            epoch: incomingEpoch,
            keyRingSize: configuration.keyRingSize
        )
        if let senderPubB64 = envelope.senderPublicKeyB64,
           let senderPubData = Data(base64Encoded: senderPubB64),
           senderPubData.count == 32,
           sender != localIdentity {
            peerPublicKeys[sender] = senderPubData
        }
        activeKeyMaterial?.zeroize()
        activeKeyMaterial = opened
        _epoch = opened.epoch
        _keyIndex = opened.keyIndex
        _lastRotationReason = envelope.rotationReason ?? .manual
        _lastRotatedAt = now
        recomputeIdentifiersLocked()

        let event = MumboE2EEKeyRotationEvent(
            keyIndex: _keyIndex,
            epoch: _epoch,
            epochID: _epochID,
            mode: configuration.mode,
            reason: _lastRotationReason,
            participantIdentity: sender,
            forwardSecrecyFingerprint: _fingerprint,
            rotatedAt: now
        )
        return MumboE2EEEpochTransition(keyMaterial: opened, envelopes: [], event: event)
        #else
        throw MumboE2EEError.keyRotationFailed("CryptoKit unavailable on this platform")
        #endif
    }

    /// Deterministically wipes all in-memory symmetric keys, ephemeral private keys, and peer state.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    private func advanceEpoch(
        reason: E2EEKeyEnvelope.RotationReason,
        mixFreshEntropy: Bool,
        advanceKeyIndex: Bool,
        now: Date
    ) throws -> MumboE2EEEpochTransition {
        lock.lock()
        defer { lock.unlock() }
        guard configuration.enabled else {
            throw MumboE2EEError.notEnabled
        }
        let nextEpoch = _epoch &+ 1
        let nextKeyIndex = advanceKeyIndex
            ? MumboE2EEKeyMaterial.normalizedIndex(_keyIndex &+ 1, ringSize: configuration.keyRingSize)
            : MumboE2EEKeyMaterial.normalizedIndex(_keyIndex, ringSize: configuration.keyRingSize)
        let targetByteCount = configuration.keySize.byteCount
        let salt = Data(configuration.ratchetSalt.utf8)

        var seedInput = Data()
        defer { MumboE2EEKeyMaterial.secureZero(&seedInput) }

        if let existing = activeKeyMaterial, !existing.isZeroized, var existingData = existing.copyKeyData() {
            defer { MumboE2EEKeyMaterial.secureZero(&existingData) }
            seedInput.append(existingData)
        }
        if mixFreshEntropy || seedInput.isEmpty {
            var fresh = try MumboE2EEKeyMaterial.generateRandomKeyBytes(byteCount: targetByteCount)
            defer { MumboE2EEKeyMaterial.secureZero(&fresh) }
            seedInput.append(contentsOf: fresh)
        }

        var derivedKey = try MumboE2EEForwardSecrecy.deriveEpochKey(
            from: seedInput,
            epoch: nextEpoch,
            keyIndex: nextKeyIndex,
            ratchetSalt: salt,
            outputByteCount: targetByteCount
        )
        defer { MumboE2EEKeyMaterial.secureZero(&derivedKey) }

        let nextMaterial = try MumboE2EEKeyMaterial(
            keyData: derivedKey,
            keyIndex: nextKeyIndex,
            epoch: nextEpoch,
            mode: configuration.mode,
            keyRingSize: configuration.keyRingSize
        )
        activeKeyMaterial?.zeroize()
        activeKeyMaterial = nextMaterial
        _epoch = nextEpoch
        _keyIndex = nextKeyIndex
        _lastRotationReason = reason
        _lastRotatedAt = now
        recomputeIdentifiersLocked()

        var envelopes: [E2EEKeyEnvelope] = []
        #if canImport(CryptoKit)
        if let privateKey = ephemeralPrivateKey, !localIdentity.isEmpty {
            let issuedAt = MediaQoSSnapshot.iso8601Now()
            for (peerID, peerPubData) in peerPublicKeys.sorted(by: { $0.key < $1.key }) {
                if let peerPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPubData) {
                    let env = try MumboE2EEKeyExchange.sealEnvelope(
                        keyMaterial: nextMaterial,
                        senderIdentity: localIdentity,
                        recipientIdentity: peerID,
                        senderPrivateKey: privateKey,
                        recipientPublicKey: peerPubKey,
                        epoch: _epoch,
                        epochID: _epochID,
                        rotationReason: reason,
                        keyFingerprint: _fingerprint,
                        issuedAt: issuedAt
                    )
                    envelopes.append(env)
                }
            }
        }
        #endif

        let event = MumboE2EEKeyRotationEvent(
            keyIndex: _keyIndex,
            epoch: _epoch,
            epochID: _epochID,
            mode: configuration.mode,
            reason: reason,
            participantIdentity: localIdentity.isEmpty ? nil : localIdentity,
            forwardSecrecyFingerprint: _fingerprint,
            rotatedAt: now
        )
        return MumboE2EEEpochTransition(keyMaterial: nextMaterial, envelopes: envelopes, event: event)
    }

    private func recomputeIdentifiersLocked() {
        var entries: [(identity: String, publicKey: Data)] = []
        #if canImport(CryptoKit)
        if let pub = ephemeralPrivateKey?.publicKey.rawRepresentation, !localIdentity.isEmpty {
            entries.append((identity: localIdentity, publicKey: pub))
        }
        #endif
        for (peerID, pub) in peerPublicKeys {
            entries.append((identity: peerID, publicKey: pub))
        }
        let fp = MumboE2EEForwardSecrecy.computeEpochFingerprint(
            roomName: roomName,
            epoch: _epoch,
            keyIndex: _keyIndex,
            participants: entries
        )
        _fingerprint = fp.isEmpty ? nil : fp
        _epochID = MumboE2EEForwardSecrecy.formatEpochID(epoch: _epoch, keyIndex: _keyIndex, fingerprint: fp)
    }

    private func resetLocked() {
        activeKeyMaterial?.zeroize()
        activeKeyMaterial = nil
        #if canImport(CryptoKit)
        ephemeralPrivateKey = nil
        #endif
        peerPublicKeys.removeAll()
        roomName = ""
        localIdentity = ""
        configuration = .disabled
        _epoch = 0
        _keyIndex = 0
        _epochID = nil
        _fingerprint = nil
        _lastRotationReason = nil
        _lastRotatedAt = nil
    }
}

// MARK: - Audio Loopback Monitoring Models (aligned with protocol/openapi.yaml #260)

/// Mutually exclusive audio loopback monitoring mode.
public enum MumboLoopbackMode: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case off
    case local
    case server

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .local: return "Local"
        case .server: return "Server"
        }
    }

    public var isActive: Bool {
        self != .off
    }

    /// Only `.local` mode zeroes the shared capture post-processing delegate in place.
    /// `.server` mode releases the normal channel microphone and publishes from its own
    /// dedicated `Room`, so global capture zeroing would silence `pubRoom` itself.
    public var pausesGlobalCaptureUplink: Bool {
        self == .local
    }
}

/// Safe default constants and clamping utilities for loopback playback gain.
public enum MumboLoopbackDefaults {
    public static let defaultGain: Double = 0.8
    public static let gainRange: ClosedRange<Double> = 0.0...1.0

    /// Clamps loopback monitoring gain into `0.0...1.0`, falling back to `defaultGain` for `NaN`.
    public static func clampGain(_ raw: Double) -> Double {
        if raw.isNaN {
            return defaultGain
        }
        if raw <= gainRange.lowerBound {
            return gainRange.lowerBound
        }
        if raw >= gainRange.upperBound {
            return gainRange.upperBound
        }
        return raw
    }
}

/// Request payload aligned with `POST /api/v1/loopback/session` (`CreateLoopbackSessionRequest`).
public struct LoopbackSessionRequest: Codable, Equatable, Sendable {
    public let identity: String
    public let displayName: String?
    public let channelID: String?

    enum CodingKeys: String, CodingKey {
        case identity
        case displayName = "display_name"
        case channelID = "channel_id"
    }

    public init(
        identity: String,
        displayName: String? = nil,
        channelID: String? = nil
    ) {
        self.identity = identity
        self.displayName = displayName
        self.channelID = channelID
    }
}

/// Ephemeral dual-identity loopback session response aligned with `POST /api/v1/loopback/session`
/// (`LoopbackSessionResponse` in `protocol/openapi.yaml`).
///
/// Redaction invariant: `description`, `debugDescription`, and `customMirror` strictly omit
/// `publisherToken`, `subscriberToken`, and `roomName` so secrets cannot leak into logs or dumps.
public struct LoopbackSessionResponse: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let sessionID: String
    public let roomName: String
    public let url: String
    public let audioProfile: ChannelAudioProfile
    public let publisherIdentity: String
    public let subscriberIdentity: String
    public let publisherToken: String
    public let subscriberToken: String
    public let tokenTTLSeconds: Int
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case roomName = "room_name"
        case url
        case audioProfile = "audio_profile"
        case publisherIdentity = "publisher_identity"
        case subscriberIdentity = "subscriber_identity"
        case publisherToken = "publisher_token"
        case subscriberToken = "subscriber_token"
        case tokenTTLSeconds = "token_ttl_seconds"
        case expiresAt = "expires_at"
    }

    public init(
        sessionID: String,
        roomName: String,
        url: String,
        audioProfile: ChannelAudioProfile,
        publisherIdentity: String,
        subscriberIdentity: String,
        publisherToken: String,
        subscriberToken: String,
        tokenTTLSeconds: Int,
        expiresAt: String
    ) {
        self.sessionID = sessionID
        self.roomName = roomName
        self.url = url
        self.audioProfile = audioProfile
        self.publisherIdentity = publisherIdentity
        self.subscriberIdentity = subscriberIdentity
        self.publisherToken = publisherToken
        self.subscriberToken = subscriberToken
        self.tokenTTLSeconds = tokenTTLSeconds
        self.expiresAt = expiresAt
    }

    public var description: String {
        "LoopbackSessionResponse(sessionID: \(sessionID), audioProfile: \(audioProfile.rawValue), tokenTTLSeconds: \(tokenTTLSeconds), expiresAt: \(expiresAt), publisherToken: [REDACTED], subscriberToken: [REDACTED], roomName: [REDACTED])"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "sessionID": sessionID,
                "audioProfile": audioProfile.rawValue,
                "tokenTTLSeconds": tokenTTLSeconds,
                "expiresAt": expiresAt,
                "publisherToken": "[REDACTED]",
                "subscriberToken": "[REDACTED]",
                "roomName": "[REDACTED]"
            ],
            displayStyle: .struct
        )
    }
}

/// Live SFU round-trip telemetry for Server Loopback mode.
/// Contains only aggregated metrics — never candidate IPs, room names, or JWTs.
public struct MumboLoopbackTelemetry: Codable, Equatable, Sendable {
    public let rttMs: Double?
    public let jitterMs: Double?
    public let packetLossRatio: Double?
    public let audioCodec: String?
    public let audioProfile: ChannelAudioProfile?
    public let bitrateKbps: Double?
    public let connectionQuality: MediaConnectionQuality
    public let updatedAt: String

    public static let empty = MumboLoopbackTelemetry()

    enum CodingKeys: String, CodingKey {
        case rttMs = "rtt_ms"
        case jitterMs = "jitter_ms"
        case packetLossRatio = "packet_loss_ratio"
        case audioCodec = "audio_codec"
        case audioProfile = "audio_profile"
        case bitrateKbps = "bitrate_kbps"
        case connectionQuality = "connection_quality"
        case updatedAt = "updated_at"
    }

    public init(
        rttMs: Double? = nil,
        jitterMs: Double? = nil,
        packetLossRatio: Double? = nil,
        audioCodec: String? = nil,
        audioProfile: ChannelAudioProfile? = nil,
        bitrateKbps: Double? = nil,
        connectionQuality: MediaConnectionQuality = .unknown,
        updatedAt: String = MediaQoSSnapshot.iso8601Now()
    ) {
        self.rttMs = rttMs.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.jitterMs = jitterMs.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.packetLossRatio = packetLossRatio.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        self.audioCodec = audioCodec.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(MediaQoSSnapshot.maxCodecLength))
        }
        self.audioProfile = audioProfile
        self.bitrateKbps = bitrateKbps.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.connectionQuality = connectionQuality
        self.updatedAt = updatedAt
    }

    public func jsonValue() -> JSONValue {
        .object([
            "rtt_ms": rttMs.map(JSONValue.double) ?? .null,
            "jitter_ms": jitterMs.map(JSONValue.double) ?? .null,
            "packet_loss_ratio": packetLossRatio.map(JSONValue.double) ?? .null,
            "audio_codec": audioCodec.map(JSONValue.string) ?? .null,
            "audio_profile": audioProfile.map { .string($0.rawValue) } ?? .null,
            "bitrate_kbps": bitrateKbps.map(JSONValue.double) ?? .null,
            "connection_quality": .string(connectionQuality.rawValue),
            "updated_at": .string(updatedAt)
        ])
    }
}

/// Strictly redacted read-only snapshot of audio loopback state for UI & MCP diagnostics.
/// Never carries `room_name`, `publisher_token`, or `subscriber_token`.
public struct MumboLoopbackStatus: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let mode: MumboLoopbackMode
    public let isActive: Bool
    public let gain: Double
    public let isOutputMuted: Bool
    public let isUplinkPaused: Bool
    public let activeSessionID: String?
    public let audioLevel: Float
    public let audioProfile: ChannelAudioProfile?
    public let telemetry: MumboLoopbackTelemetry?
    public let serverDisabledReason: String?
    public let errorMessage: String?

    public static let off = MumboLoopbackStatus()

    public init(
        mode: MumboLoopbackMode = .off,
        isActive: Bool = false,
        gain: Double = MumboLoopbackDefaults.defaultGain,
        isOutputMuted: Bool = false,
        isUplinkPaused: Bool = false,
        activeSessionID: String? = nil,
        audioLevel: Float = 0.0,
        audioProfile: ChannelAudioProfile? = nil,
        telemetry: MumboLoopbackTelemetry? = nil,
        serverDisabledReason: String? = nil,
        errorMessage: String? = nil
    ) {
        self.mode = mode
        self.isActive = isActive
        self.gain = MumboLoopbackDefaults.clampGain(gain)
        self.isOutputMuted = isOutputMuted
        self.isUplinkPaused = isUplinkPaused
        self.activeSessionID = activeSessionID
        self.audioLevel = audioLevel.isFinite ? max(0.0, min(1.0, audioLevel)) : 0.0
        self.audioProfile = audioProfile
        self.telemetry = telemetry
        self.serverDisabledReason = serverDisabledReason
        self.errorMessage = errorMessage
    }

    public func jsonValue() -> JSONValue {
        .object([
            "mode": .string(mode.rawValue),
            "is_active": .bool(isActive),
            "gain": .double(gain),
            "is_output_muted": .bool(isOutputMuted),
            "is_uplink_paused": .bool(isUplinkPaused),
            "active_session_id": activeSessionID.map(JSONValue.string) ?? .null,
            "audio_level": .double(Double(audioLevel)),
            "audio_profile": audioProfile.map { .string($0.rawValue) } ?? .null,
            "telemetry": telemetry?.jsonValue() ?? .null,
            "server_disabled_reason": serverDisabledReason.map(JSONValue.string) ?? .null,
            "error_message": errorMessage.map(JSONValue.string) ?? .null
        ])
    }

    public var description: String {
        "MumboLoopbackStatus(mode: \(mode.rawValue), isActive: \(isActive), gain: \(gain), isOutputMuted: \(isOutputMuted), isUplinkPaused: \(isUplinkPaused), activeSessionID: \(activeSessionID ?? "none"), audioProfile: \(audioProfile?.rawValue ?? "none"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "mode": mode.rawValue,
                "isActive": isActive,
                "gain": gain,
                "isOutputMuted": isOutputMuted,
                "isUplinkPaused": isUplinkPaused,
                "activeSessionID": activeSessionID ?? "",
                "audioProfile": audioProfile?.rawValue ?? "",
                "serverDisabledReason": serverDisabledReason ?? "",
                "errorMessage": errorMessage ?? ""
            ],
            displayStyle: .struct
        )
    }
}

// MARK: - User Profiles & Avatar ETag Cache (#327 / #350)

public enum MumboProfileLimits {
    public static let maxUserIDLength = 128
    public static let maxDisplayNameLength = 128
    public static let maxBioBytes = 2048
    public static let defaultMaxAvatarBytes = 2 * 1024 * 1024
    public static let maxAvatarDimension = 512
    public static let supportedAvatarMIMETypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/webp"
    ]
}

public struct MumboUserProfile: Codable, Identifiable, Equatable, Sendable {
    public var id: String { userID }
    public let userID: String
    public let displayName: String?
    public let bio: String
    public let hasAvatar: Bool
    public let avatarETag: String?
    public let avatarMIMEType: String?
    public let avatarSizeBytes: Int64?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
        case bio
        case hasAvatar = "has_avatar"
        case avatarETag = "avatar_etag"
        case avatarMIMEType = "avatar_mime_type"
        case avatarSizeBytes = "avatar_size_bytes"
        case updatedAt = "updated_at"
    }

    public init(
        userID: String,
        displayName: String? = nil,
        bio: String = "",
        hasAvatar: Bool = false,
        avatarETag: String? = nil,
        avatarMIMEType: String? = nil,
        avatarSizeBytes: Int64? = nil,
        updatedAt: String? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.bio = bio
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
        self.avatarMIMEType = avatarMIMEType
        self.avatarSizeBytes = avatarSizeBytes
        self.updatedAt = updatedAt
    }
}

public struct MumboUpdateUserProfileRequest: Codable, Equatable, Sendable {
    public let displayName: String?
    public let bio: String?

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case bio
    }

    public init(displayName: String? = nil, bio: String? = nil) {
        self.displayName = displayName
        self.bio = bio
    }
}

public struct MumboAvatarUploadResponse: Codable, Equatable, Sendable {
    public let userID: String
    public let contentType: String
    public let eTag: String
    public let sizeBytes: Int64
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case contentType = "content_type"
        case eTag = "etag"
        case sizeBytes = "size_bytes"
        case updatedAt = "updated_at"
    }

    public init(
        userID: String,
        contentType: String,
        eTag: String,
        sizeBytes: Int64,
        updatedAt: String
    ) {
        self.userID = userID
        self.contentType = contentType
        self.eTag = eTag
        self.sizeBytes = sizeBytes
        self.updatedAt = updatedAt
    }
}

public struct MumboAdminResetUserBioRequest: Codable, Equatable, Sendable {
    public let reason: String?

    public init(reason: String? = nil) {
        self.reason = reason
    }
}

public struct MumboAdminResetUserBioResponse: Codable, Equatable, Sendable {
    public let userID: String
    public let hadBio: Bool
    public let profile: MumboUserProfile

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case hadBio = "had_bio"
        case profile
    }

    public init(userID: String, hadBio: Bool, profile: MumboUserProfile) {
        self.userID = userID
        self.hadBio = hadBio
        self.profile = profile
    }
}

public enum MumboAvatarDownloadResult: Equatable, Sendable {
    case data(Data, mimeType: String, eTag: String?)
    case notModified
}

public enum MumboProfileValidationError: Error, Equatable, LocalizedError, Sendable {
    case invalidUserID(String)
    case displayNameTooLong(maxCharacters: Int)
    case bioTooLarge(maxBytes: Int, actualBytes: Int)
    case disallowedRawHTML(field: String)
    case disallowedURIScheme(field: String)
    case emptyUpdate
    case invalidAvatarData
    case avatarTooLarge(maxBytes: Int, actualBytes: Int)
    case unsupportedAvatarMIMEType(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidUserID(reason):
            return "Invalid user ID: \(reason)"
        case let .displayNameTooLong(maxCharacters):
            return "Display name must be \(maxCharacters) characters or fewer."
        case let .bioTooLarge(maxBytes, actualBytes):
            return "Bio exceeds the \(maxBytes)-byte limit (\(actualBytes) bytes)."
        case let .disallowedRawHTML(field):
            return "Raw HTML tags are not permitted in \(field)."
        case let .disallowedURIScheme(field):
            return "Unsafe URI scheme is not permitted in \(field)."
        case .emptyUpdate:
            return "No profile changes to save."
        case .invalidAvatarData:
            return "Avatar image data must not be empty."
        case let .avatarTooLarge(maxBytes, actualBytes):
            let maxMB = String(format: "%.1f", Double(maxBytes) / 1_048_576.0)
            let actualMB = String(format: "%.1f", Double(actualBytes) / 1_048_576.0)
            return "Avatar exceeds \(maxMB) MB (\(actualMB) MB)."
        case let .unsupportedAvatarMIMEType(mimeType):
            return "Unsupported avatar image type: \(mimeType). Use PNG, JPEG, or WebP."
        }
    }
}

public enum MumboProfileValidation {
    private static let rawHTMLTagRegex = try? NSRegularExpression(
        pattern: #"(?i)</?[a-z][a-z0-9-]*(?:[\s/][^>]*)?/?>|<!--|<!doctype\b"#,
        options: []
    )
    private static let dangerousSchemeRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html\b"#,
        options: []
    )

    public static func validateUserID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboProfileValidationError.invalidUserID("user id is required")
        }
        guard trimmed.unicodeScalars.count <= MumboProfileLimits.maxUserIDLength else {
            throw MumboProfileValidationError.invalidUserID("exceeds \(MumboProfileLimits.maxUserIDLength) characters")
        }
        guard trimmed != "." && trimmed != ".." else {
            throw MumboProfileValidationError.invalidUserID("disallowed path segment")
        }
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == "\\" {
                throw MumboProfileValidationError.invalidUserID("contains disallowed characters")
            }
        }
        return trimmed
    }

    public static func validateDisplayName(_ raw: String) throws -> String {
        let cleaned = raw
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count <= MumboProfileLimits.maxDisplayNameLength else {
            throw MumboProfileValidationError.displayNameTooLong(maxCharacters: MumboProfileLimits.maxDisplayNameLength)
        }
        if containsRawHTML(cleaned) {
            throw MumboProfileValidationError.disallowedRawHTML(field: "display name")
        }
        if containsDangerousScheme(cleaned) {
            throw MumboProfileValidationError.disallowedURIScheme(field: "display name")
        }
        return cleaned
    }

    public static func validateBio(_ raw: String) throws -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let byteCount = normalized.utf8.count
        guard byteCount <= MumboProfileLimits.maxBioBytes else {
            throw MumboProfileValidationError.bioTooLarge(
                maxBytes: MumboProfileLimits.maxBioBytes,
                actualBytes: byteCount
            )
        }
        if containsRawHTML(normalized) {
            throw MumboProfileValidationError.disallowedRawHTML(field: "bio")
        }
        if containsDangerousScheme(normalized) {
            throw MumboProfileValidationError.disallowedURIScheme(field: "bio")
        }
        return normalized
    }

    public static func validateAvatarUpload(
        data: Data,
        contentType: String,
        maxBytes: Int = MumboProfileLimits.defaultMaxAvatarBytes
    ) throws -> String {
        guard !data.isEmpty else {
            throw MumboProfileValidationError.invalidAvatarData
        }
        guard data.count <= maxBytes else {
            throw MumboProfileValidationError.avatarTooLarge(maxBytes: maxBytes, actualBytes: data.count)
        }
        guard !contentType.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
            throw MumboProfileValidationError.unsupportedAvatarMIMEType("invalid header characters")
        }
        let cleanedMIME = contentType
            .split(separator: ";", maxSplits: 1)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        guard MumboProfileLimits.supportedAvatarMIMETypes.contains(cleanedMIME) else {
            throw MumboProfileValidationError.unsupportedAvatarMIMEType(cleanedMIME.isEmpty ? "empty" : cleanedMIME)
        }
        return cleanedMIME
    }

    public static func containsRawHTML(_ text: String) -> Bool {
        guard let regex = rawHTMLTagRegex else { return false }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    public static func containsDangerousScheme(_ text: String) -> Bool {
        guard let regex = dangerousSchemeRegex else { return false }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}

/// Memory + optional disk ETag cache for user avatars, reusing `MumboAttachmentCache`
/// for bounded in-memory LRU eviction and isolating every entry by a length-prefixed
/// SHA-256 key over `(serverKey, identity, targetUserID)`.
/// Never stores bearer JWTs, raw server URLs, or raw usernames in cache filenames.
public final class MumboAvatarCache: @unchecked Sendable {
    private struct DiskMetadata: Codable {
        let mimeType: String
        let eTag: String?
        let cachedAtEpochMs: Int64
    }

    private let memoryCache: MumboAttachmentCache
    private let diskDirectory: URL?
    private let maxDiskBytes: Int
    private let diskLock = NSLock()

    public init(
        maxMemoryBytes: Int = 16 * 1024 * 1024,
        maxDiskBytes: Int = 24 * 1024 * 1024,
        diskDirectory: URL? = MumboAvatarCache.defaultDiskDirectory()
    ) {
        self.memoryCache = MumboAttachmentCache(maxTotalBytes: maxMemoryBytes)
        self.maxDiskBytes = max(1024 * 1024, maxDiskBytes)
        self.diskDirectory = diskDirectory
    }

    public static func defaultDiskDirectory() -> URL? {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("io.github.mumboorg.mumbo/avatar-cache", isDirectory: true)
    }

    /// Length-prefixed SHA-256 digest preventing delimiter-collision attacks across
    /// `(serverKey, identity, targetUserID)`.
    public static func scopedDigest(
        serverKey: String,
        identity: String,
        targetUserID: String
    ) -> String {
        let payload = "\(serverKey.utf8.count):\(serverKey)|\(identity.utf8.count):\(identity)|\(targetUserID.utf8.count):\(targetUserID)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Length-prefixed SHA-256 digest over `(serverKey, identity, targetUserID, versionKey, maxPixelSize)`
    /// for in-memory decoded avatar caches so no delimiter collision or cross-session reuse can occur.
    public static func scopedDecodeDigest(
        serverKey: String,
        identity: String,
        targetUserID: String,
        versionKey: String?,
        maxPixelSize: Int
    ) -> String {
        let ver = versionKey ?? ""
        let sizeStr = String(max(32, maxPixelSize))
        let payload = [
            "\(serverKey.utf8.count):\(serverKey)",
            "\(identity.utf8.count):\(identity)",
            "\(targetUserID.utf8.count):\(targetUserID)",
            "\(ver.utf8.count):\(ver)",
            "\(sizeStr.utf8.count):\(sizeStr)"
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func normalizeETag(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func formatStrongETag(_ raw: String?) -> String? {
        guard let normalized = normalizeETag(raw) else { return nil }
        return "\"\(normalized)\""
    }

    public static func etagsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = normalizeETag(lhs), let b = normalizeETag(rhs) else { return false }
        return a == b
    }

    public func get(
        targetUserID: String,
        serverKey: String = "",
        identity: String = ""
    ) -> (data: Data, mimeType: String, eTag: String?)? {
        let digest = Self.scopedDigest(serverKey: serverKey, identity: identity, targetUserID: targetUserID)
        let memID = "avatar:\(digest)"
        if let hit = memoryCache.get(id: memID, variant: .original, serverKey: "", identity: "") {
            return hit
        }
        guard let diskDirectory else { return nil }
        let imgURL = diskDirectory.appendingPathComponent("\(digest).img")
        let metaURL = diskDirectory.appendingPathComponent("\(digest).json")
        diskLock.lock()
        let loaded: (Data, DiskMetadata)? = {
            guard let data = try? Data(contentsOf: imgURL),
                  let metaData = try? Data(contentsOf: metaURL),
                  let meta = try? JSONDecoder().decode(DiskMetadata.self, from: metaData) else {
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: imgURL.path)
            return (data, meta)
        }()
        diskLock.unlock()

        guard let (data, meta) = loaded else { return nil }
        memoryCache.set(
            id: memID,
            variant: .original,
            data: data,
            mimeType: meta.mimeType,
            eTag: meta.eTag,
            serverKey: "",
            identity: ""
        )
        return (data, meta.mimeType, meta.eTag)
    }

    public func set(
        targetUserID: String,
        data: Data,
        mimeType: String,
        eTag: String? = nil,
        serverKey: String = "",
        identity: String = ""
    ) {
        let digest = Self.scopedDigest(serverKey: serverKey, identity: identity, targetUserID: targetUserID)
        let memID = "avatar:\(digest)"
        let formattedETag = Self.formatStrongETag(eTag)
        memoryCache.set(
            id: memID,
            variant: .original,
            data: data,
            mimeType: mimeType,
            eTag: formattedETag,
            serverKey: "",
            identity: ""
        )

        guard let diskDirectory, data.count <= maxDiskBytes else { return }
        let imgURL = diskDirectory.appendingPathComponent("\(digest).img")
        let metaURL = diskDirectory.appendingPathComponent("\(digest).json")
        let meta = DiskMetadata(
            mimeType: mimeType,
            eTag: formattedETag,
            cachedAtEpochMs: Int64((Date().timeIntervalSince1970 * 1000).rounded())
        )
        guard let metaData = try? JSONEncoder().encode(meta) else { return }

        diskLock.lock()
        defer { diskLock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        try? data.write(to: imgURL, options: .atomic)
        try? metaData.write(to: metaURL, options: .atomic)
        pruneDiskIfNeeded(fm: fm, directory: diskDirectory)
    }

    public func invalidate(
        targetUserID: String,
        serverKey: String = "",
        identity: String = ""
    ) {
        let digest = Self.scopedDigest(serverKey: serverKey, identity: identity, targetUserID: targetUserID)
        let memID = "avatar:\(digest)"
        memoryCache.remove(id: memID, variant: .original, serverKey: "", identity: "")
        guard let diskDirectory else { return }
        let imgURL = diskDirectory.appendingPathComponent("\(digest).img")
        let metaURL = diskDirectory.appendingPathComponent("\(digest).json")
        diskLock.lock()
        defer { diskLock.unlock() }
        try? FileManager.default.removeItem(at: imgURL)
        try? FileManager.default.removeItem(at: metaURL)
    }

    public func clearMemoryOnly() {
        memoryCache.clearAll()
    }

    public func clearAll() {
        memoryCache.clearAll()
        guard let diskDirectory else { return }
        diskLock.lock()
        defer { diskLock.unlock() }
        let fm = FileManager.default
        if let contents = try? fm.contentsOfDirectory(at: diskDirectory, includingPropertiesForKeys: nil) {
            for url in contents {
                try? fm.removeItem(at: url)
            }
        }
    }

    public func cachedMemoryByteCount() -> Int {
        memoryCache.cachedByteCount()
    }

    public func cachedDiskByteCount() -> Int {
        guard let diskDirectory else { return 0 }
        diskLock.lock()
        defer { diskLock.unlock() }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return contents
            .filter { $0.pathExtension == "img" }
            .reduce(0) { sum, url in
                sum + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
    }

    private func pruneDiskIfNeeded(fm: FileManager, directory: URL) {
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var imageEntries: [(url: URL, size: Int, mtime: Date)] = []
        var totalSize = 0
        for url in contents where url.pathExtension == "img" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate ?? .distantPast
            imageEntries.append((url, size, mtime))
            totalSize += size
        }
        guard totalSize > maxDiskBytes else { return }
        imageEntries.sort { $0.mtime < $1.mtime }
        for entry in imageEntries {
            if totalSize <= maxDiskBytes { break }
            try? fm.removeItem(at: entry.url)
            let metaURL = entry.url.deletingPathExtension().appendingPathExtension("json")
            try? fm.removeItem(at: metaURL)
            totalSize -= entry.size
        }
    }
}

// MARK: - Distributed Media Nodes & Split Live-Stream Tokens (dist-1 / #771)

/// Redacts query strings and fragments from URLs before logging or surfacing errors.
public func mumboRedactedURLString(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if var components = URLComponents(string: trimmed) {
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        if let sanitized = components.string {
            return sanitized
        }
    }
    let noFragment = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
    return noFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? noFragment
}

public enum MediaNodeCapability: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case voice
    case stream
}

public enum MediaNodeHealthStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case unknown
    case healthy
    case degraded
    case unhealthy
}

/// Compact redacted summary of a distributed media node for channel node pickers.
public struct MediaNodeSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let region: String?
    public let capabilities: [MediaNodeCapability]
    public let enabled: Bool
    public let isDefault: Bool
    public let healthStatus: MediaNodeHealthStatus
    public let healthLatencyMs: Int

    public init(
        id: String,
        name: String,
        region: String? = nil,
        capabilities: [MediaNodeCapability] = [.voice, .stream],
        enabled: Bool = true,
        isDefault: Bool = false,
        healthStatus: MediaNodeHealthStatus = .unknown,
        healthLatencyMs: Int = 0
    ) {
        self.id = id
        self.name = name
        self.region = region
        self.capabilities = capabilities
        self.enabled = enabled
        self.isDefault = isDefault
        self.healthStatus = healthStatus
        self.healthLatencyMs = healthLatencyMs
    }

    public func supports(_ capability: MediaNodeCapability) -> Bool {
        capabilities.contains(capability)
    }

    public var displayLabel: String {
        let trimmedRegion = region?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedRegion.isEmpty {
            return "\(name) (\(trimmedRegion))"
        }
        return name
    }
}

/// Redacted media node record returned by `/api/v1/admin/nodes*`.
/// Strictly omits `api_secret` and raw `api_key`.
public struct AdminMediaNode: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let region: String?
    public let wsURL: String
    public let apiURL: String?
    public let publicWHIPURL: String?
    public let hasAPIKey: Bool
    public let apiKeyHint: String?
    public let hasAPISecret: Bool
    public let capabilities: [MediaNodeCapability]
    public let enabled: Bool
    public let isDefault: Bool
    public let priority: Int
    public let maxRooms: Int
    public let healthStatus: MediaNodeHealthStatus
    public let healthLatencyMs: Int
    public let lastProbeAt: String?
    public let voiceChannelCount: Int?
    public let streamChannelCount: Int?
    public let createdAt: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case region
        case wsURL = "ws_url"
        case apiURL = "api_url"
        case publicWHIPURL = "public_whip_url"
        case hasAPIKey = "has_api_key"
        case apiKeyHint = "api_key_hint"
        case hasAPISecret = "has_api_secret"
        case capabilities
        case enabled
        case isDefault = "is_default"
        case priority
        case maxRooms = "max_rooms"
        case healthStatus = "health_status"
        case healthLatencyMs = "health_latency_ms"
        case lastProbeAt = "last_probe_at"
        case voiceChannelCount = "voice_channel_count"
        case streamChannelCount = "stream_channel_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        name: String,
        region: String? = nil,
        wsURL: String,
        apiURL: String? = nil,
        publicWHIPURL: String? = nil,
        hasAPIKey: Bool = true,
        apiKeyHint: String? = nil,
        hasAPISecret: Bool = true,
        capabilities: [MediaNodeCapability] = [.voice, .stream],
        enabled: Bool = true,
        isDefault: Bool = false,
        priority: Int = 0,
        maxRooms: Int = 0,
        healthStatus: MediaNodeHealthStatus = .unknown,
        healthLatencyMs: Int = 0,
        lastProbeAt: String? = nil,
        voiceChannelCount: Int? = nil,
        streamChannelCount: Int? = nil,
        createdAt: String = "",
        updatedAt: String = ""
    ) {
        self.id = id
        self.name = name
        self.region = region
        self.wsURL = wsURL
        self.apiURL = apiURL
        self.publicWHIPURL = publicWHIPURL
        self.hasAPIKey = hasAPIKey
        self.apiKeyHint = apiKeyHint
        self.hasAPISecret = hasAPISecret
        self.capabilities = capabilities
        self.enabled = enabled
        self.isDefault = isDefault
        self.priority = priority
        self.maxRooms = maxRooms
        self.healthStatus = healthStatus
        self.healthLatencyMs = healthLatencyMs
        self.lastProbeAt = lastProbeAt
        self.voiceChannelCount = voiceChannelCount
        self.streamChannelCount = streamChannelCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var summary: MediaNodeSummary {
        MediaNodeSummary(
            id: id,
            name: name,
            region: region,
            capabilities: capabilities,
            enabled: enabled,
            isDefault: isDefault,
            healthStatus: healthStatus,
            healthLatencyMs: healthLatencyMs
        )
    }

    public func supports(_ capability: MediaNodeCapability) -> Bool {
        capabilities.contains(capability)
    }
}

public struct MediaNodeListResponse: Codable, Equatable, Sendable {
    public let items: [AdminMediaNode]

    public init(items: [AdminMediaNode]) {
        self.items = items
    }
}

/// Write-only payload for `POST /api/v1/admin/nodes`. Redacts `api_key` and `api_secret` in descriptions.
public struct CreateMediaNodeRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: String
    public let name: String
    public let region: String?
    public let wsURL: String
    public let apiURL: String?
    public let publicWHIPURL: String?
    public let apiKey: String
    public let apiSecret: String
    public let capabilities: [MediaNodeCapability]
    public let enabled: Bool?
    public let priority: Int?
    public let maxRooms: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case region
        case wsURL = "ws_url"
        case apiURL = "api_url"
        case publicWHIPURL = "public_whip_url"
        case apiKey = "api_key"
        case apiSecret = "api_secret"
        case capabilities
        case enabled
        case priority
        case maxRooms = "max_rooms"
    }

    public init(
        id: String,
        name: String,
        region: String? = nil,
        wsURL: String,
        apiURL: String? = nil,
        publicWHIPURL: String? = nil,
        apiKey: String,
        apiSecret: String,
        capabilities: [MediaNodeCapability],
        enabled: Bool? = nil,
        priority: Int? = nil,
        maxRooms: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.region = region
        self.wsURL = wsURL
        self.apiURL = apiURL
        self.publicWHIPURL = publicWHIPURL
        self.apiKey = apiKey
        self.apiSecret = apiSecret
        self.capabilities = capabilities
        self.enabled = enabled
        self.priority = priority
        self.maxRooms = maxRooms
    }

    public var description: String {
        "CreateMediaNodeRequest(id: \(id), name: \(name), wsURL: \(mumboRedactedURLString(wsURL)), apiKey: [REDACTED], apiSecret: [REDACTED], capabilities: \(capabilities.map(\.rawValue)))"
    }

    public var debugDescription: String { description }
}

/// Write-only partial update payload for `PATCH /api/v1/admin/nodes/{id}`. Redacts secrets in descriptions.
public struct UpdateMediaNodeRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let name: String?
    public let region: String?
    public let wsURL: String?
    public let apiURL: String?
    public let publicWHIPURL: String?
    public let apiKey: String?
    public let apiSecret: String?
    public let capabilities: [MediaNodeCapability]?
    public let enabled: Bool?
    public let priority: Int?
    public let maxRooms: Int?

    enum CodingKeys: String, CodingKey {
        case name
        case region
        case wsURL = "ws_url"
        case apiURL = "api_url"
        case publicWHIPURL = "public_whip_url"
        case apiKey = "api_key"
        case apiSecret = "api_secret"
        case capabilities
        case enabled
        case priority
        case maxRooms = "max_rooms"
    }

    public init(
        name: String? = nil,
        region: String? = nil,
        wsURL: String? = nil,
        apiURL: String? = nil,
        publicWHIPURL: String? = nil,
        apiKey: String? = nil,
        apiSecret: String? = nil,
        capabilities: [MediaNodeCapability]? = nil,
        enabled: Bool? = nil,
        priority: Int? = nil,
        maxRooms: Int? = nil
    ) {
        self.name = name
        self.region = region
        self.wsURL = wsURL
        self.apiURL = apiURL
        self.publicWHIPURL = publicWHIPURL
        self.apiKey = apiKey
        self.apiSecret = apiSecret
        self.capabilities = capabilities
        self.enabled = enabled
        self.priority = priority
        self.maxRooms = maxRooms
    }

    public var description: String {
        let keyStatus = apiKey == nil ? "unchanged" : "[REDACTED]"
        let secretStatus = apiSecret == nil ? "unchanged" : "[REDACTED]"
        return "UpdateMediaNodeRequest(name: \(name ?? "nil"), apiKey: \(keyStatus), apiSecret: \(secretStatus))"
    }

    public var debugDescription: String { description }
}

public struct MediaNodeProbeResponse: Codable, Equatable, Sendable {
    public let nodeID: String
    public let status: MediaNodeHealthStatus
    public let latencyMs: Int
    public let roomCount: Int
    public let errorMessage: String?
    public let probedAt: String

    enum CodingKeys: String, CodingKey {
        case nodeID = "node_id"
        case status
        case latencyMs = "latency_ms"
        case roomCount = "room_count"
        case errorMessage = "error_message"
        case probedAt = "probed_at"
    }
}

public struct DeleteMediaNodeResponse: Codable, Equatable, Sendable {
    public let deleted: Bool
    public let nodeID: String
    public let reassignedChannels: Int
    public let reassignedTo: String?

    enum CodingKeys: String, CodingKey {
        case deleted
        case nodeID = "node_id"
        case reassignedChannels = "reassigned_channels"
        case reassignedTo = "reassigned_to"
    }
}

public enum LiveStreamTokenRole: String, Codable, Equatable, Hashable, Sendable {
    case viewer
    case broadcaster
}

public struct LiveStreamTokenRequest: Codable, Equatable, Sendable {
    public let role: LiveStreamTokenRole?

    public init(role: LiveStreamTokenRole? = .viewer) {
        self.role = role
    }
}

/// Response from `POST /api/v1/channels/{id}/live/token`. Redacts raw JWT in descriptions.
public struct LiveStreamTokenResponse: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: String
    public let token: String
    public let channelID: String
    public let roomName: String
    public let streamNodeID: String
    public let streamNodeRegion: String?
    public let role: LiveStreamTokenRole
    public let identity: String
    public let displayName: String
    public let expiresAt: String
    public let tokenTTLSeconds: Int
    public let serverTime: String

    enum CodingKeys: String, CodingKey {
        case url
        case token
        case channelID = "channel_id"
        case roomName = "room_name"
        case streamNodeID = "stream_node_id"
        case streamNodeRegion = "stream_node_region"
        case role
        case identity
        case displayName = "display_name"
        case expiresAt = "expires_at"
        case tokenTTLSeconds = "token_ttl_seconds"
        case serverTime = "server_time"
    }

    public init(
        url: String,
        token: String,
        channelID: String,
        roomName: String,
        streamNodeID: String,
        streamNodeRegion: String? = nil,
        role: LiveStreamTokenRole,
        identity: String,
        displayName: String,
        expiresAt: String,
        tokenTTLSeconds: Int = 3600,
        serverTime: String = ""
    ) {
        self.url = url
        self.token = token
        self.channelID = channelID
        self.roomName = roomName
        self.streamNodeID = streamNodeID
        self.streamNodeRegion = streamNodeRegion
        self.role = role
        self.identity = identity
        self.displayName = displayName
        self.expiresAt = expiresAt
        self.tokenTTLSeconds = tokenTTLSeconds
        self.serverTime = serverTime
    }

    public var description: String {
        "LiveStreamTokenResponse(channelID: \(channelID), roomName: \(roomName), streamNodeID: \(streamNodeID), region: \(streamNodeRegion ?? ""), role: \(role.rawValue), url: \(mumboRedactedURLString(url)), token: [REDACTED])"
    }

    public var debugDescription: String { description }
}
