import Foundation

// MARK: - Control Plane DTOs (aligned with protocol/openapi.yaml)

public struct HealthResponse: Codable, Equatable, Sendable {
    public let status: String

    public init(status: String) {
        self.status = status
    }
}

public struct MumboServerInfo: Codable, Equatable, Sendable {
    public let name: String
    public let version: String
    public let protocolVersion: String
    public let livekitURL: String
    public let rootChannelID: String
    public let channelCount: Int
    public let mcpEndpoint: String?

    enum CodingKeys: String, CodingKey {
        case name
        case version
        case protocolVersion = "protocol_version"
        case livekitURL = "livekit_url"
        case rootChannelID = "root_channel_id"
        case channelCount = "channel_count"
        case mcpEndpoint = "mcp_endpoint"
    }

    public init(
        name: String,
        version: String,
        protocolVersion: String,
        livekitURL: String,
        rootChannelID: String,
        channelCount: Int,
        mcpEndpoint: String? = nil
    ) {
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
        self.livekitURL = livekitURL
        self.rootChannelID = rootChannelID
        self.channelCount = channelCount
        self.mcpEndpoint = mcpEndpoint
    }
}

public struct MumboChannel: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let parentID: String?
    public let name: String
    public let description: String
    public let position: Int
    public let maxUsers: Int
    public let audioProfile: ChannelAudioProfile?
    public let roomName: String
    public let createdAt: String

    public var effectiveAudioProfile: ChannelAudioProfile {
        audioProfile ?? .voice
    }

    enum CodingKeys: String, CodingKey {
        case id
        case parentID = "parent_id"
        case name
        case description
        case position
        case maxUsers = "max_users"
        case audioProfile = "audio_profile"
        case roomName = "room_name"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        parentID: String?,
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        audioProfile: ChannelAudioProfile? = nil,
        roomName: String,
        createdAt: String
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.description = description
        self.position = position
        self.maxUsers = maxUsers
        self.audioProfile = audioProfile
        self.roomName = roomName
        self.createdAt = createdAt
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
    public let audioProfile: ChannelAudioProfile?

    enum CodingKeys: String, CodingKey {
        case parentID = "parent_id"
        case name
        case description
        case position
        case maxUsers = "max_users"
        case audioProfile = "audio_profile"
    }

    public init(
        parentID: String = "root",
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        audioProfile: ChannelAudioProfile? = nil
    ) {
        self.parentID = parentID
        self.name = name
        self.description = description
        self.position = position
        self.maxUsers = maxUsers
        self.audioProfile = audioProfile
    }
}

public struct JoinTokenRequest: Codable, Equatable, Sendable {
    public let identity: String
    public let displayName: String
    public let metadata: String
    public let attributes: [String: String]?

    enum CodingKeys: String, CodingKey {
        case identity
        case displayName = "display_name"
        case metadata
        case attributes
    }

    public init(
        identity: String,
        displayName: String = "",
        metadata: String = "",
        attributes: [String: String]? = nil
    ) {
        self.identity = identity
        self.displayName = displayName
        self.metadata = metadata
        self.attributes = attributes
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
    public let expiresAt: String

    public var effectiveAudioProfile: ChannelAudioProfile {
        audioProfile ?? audioPreset?.profile ?? .voice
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
        case expiresAt = "expires_at"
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
        expiresAt: String
    ) {
        self.url = url
        self.token = token
        self.channelID = channelID
        self.roomName = roomName
        self.identity = identity
        self.displayName = displayName
        self.audioProfile = audioProfile
        self.audioPreset = audioPreset
        self.expiresAt = expiresAt
    }
}

public struct PresenceParticipant: Codable, Identifiable, Equatable, Sendable {
    public var id: String { identity }
    public let identity: String
    public let displayName: String
    public let channelID: String
    public let roomName: String
    public let isMuted: Bool
    public let metadata: String?
    public let attributes: [String: String]?
    public let hidden: Bool?
    public let agent: Bool?
    public let recorder: Bool?
    public let joinedAt: String

    enum CodingKeys: String, CodingKey {
        case identity
        case displayName = "display_name"
        case channelID = "channel_id"
        case roomName = "room_name"
        case isMuted = "is_muted"
        case metadata
        case attributes
        case hidden
        case agent
        case recorder
        case joinedAt = "joined_at"
    }

    public init(
        identity: String,
        displayName: String,
        channelID: String,
        roomName: String,
        isMuted: Bool = false,
        metadata: String? = nil,
        attributes: [String: String]? = nil,
        hidden: Bool? = nil,
        agent: Bool? = nil,
        recorder: Bool? = nil,
        joinedAt: String
    ) {
        self.identity = identity
        self.displayName = displayName
        self.channelID = channelID
        self.roomName = roomName
        self.isMuted = isMuted
        self.metadata = metadata
        self.attributes = attributes
        self.hidden = hidden
        self.agent = agent
        self.recorder = recorder
        self.joinedAt = joinedAt
    }
}

public struct PresenceResponse: Codable, Equatable, Sendable {
    public let participants: [PresenceParticipant]

    public init(participants: [PresenceParticipant]) {
        self.participants = participants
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

public struct MumboServerBookmark: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var baseURLString: String
    public var identity: String
    public var displayName: String

    public init(
        id: UUID = UUID(),
        name: String,
        baseURLString: String,
        identity: String,
        displayName: String
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.identity = identity
        self.displayName = displayName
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

public struct MumboToast: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let type: MumboToastType
    public let message: String

    public init(id: UUID = UUID(), type: MumboToastType, message: String) {
        self.id = id
        self.type = type
        self.message = message
    }
}

public struct MumboAudioDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let isDefault: Bool

    public init(id: String, name: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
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
    public let id: UUID
    public let senderID: String
    public let senderName: String
    public let channelID: String
    public let body: String
    public let sentAt: Date

    public init(
        id: UUID = UUID(),
        senderID: String,
        senderName: String,
        channelID: String,
        body: String,
        sentAt: Date = Date()
    ) {
        self.id = id
        self.senderID = senderID
        self.senderName = senderName
        self.channelID = channelID
        self.body = body
        self.sentAt = sentAt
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
            senderID: verifiedSenderID,
            senderName: verifiedSenderName,
            channelID: verifiedChannelID,
            body: decoded.body,
            sentAt: decoded.sentAt
        )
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
    public var talkingState: MumboTalkingState
    public var isSelf: Bool
    public var isLocalMuted: Bool
    public var localVolume: Double
    public var audioLevel: Float
    public var attributes: [String: String]?
    public var isHidden: Bool?
    public var isAgent: Bool?
    public var isRecorder: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case channelID = "channel_id"
        case isMuted = "is_muted"
        case isDeafened = "is_deafened"
        case talkingState = "talking_state"
        case isSelf = "is_self"
        case isLocalMuted = "is_local_muted"
        case localVolume = "local_volume"
        case audioLevel = "audio_level"
        case attributes
        case isHidden = "is_hidden"
        case isAgent = "is_agent"
        case isRecorder = "is_recorder"
    }

    public init(
        id: String,
        displayName: String,
        channelID: String,
        isMuted: Bool = false,
        isDeafened: Bool = false,
        talkingState: MumboTalkingState = .passive,
        isSelf: Bool = false,
        isLocalMuted: Bool = false,
        localVolume: Double = 1.0,
        audioLevel: Float = 0.0,
        attributes: [String: String]? = nil,
        isHidden: Bool? = nil,
        isAgent: Bool? = nil,
        isRecorder: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.channelID = channelID
        self.isMuted = isMuted
        self.isDeafened = isDeafened
        self.talkingState = talkingState
        self.isSelf = isSelf
        self.isLocalMuted = isLocalMuted
        self.localVolume = localVolume
        self.audioLevel = audioLevel
        self.attributes = attributes
        self.isHidden = isHidden
        self.isAgent = isAgent
        self.isRecorder = isRecorder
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
