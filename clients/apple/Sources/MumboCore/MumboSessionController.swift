import Foundation

public struct MumboClientDebugEvent: Codable, Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let timestampISO8601: String
    public let type: String
    public let summary: String
    public let data: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id
        case timestampISO8601 = "timestamp"
        case type
        case summary
        case data
    }

    public init(
        id: UInt64,
        timestampISO8601: String,
        type: String,
        summary: String,
        data: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.timestampISO8601 = timestampISO8601
        self.type = type
        self.summary = summary
        self.data = data
    }
}

/// Shared `@MainActor` session controller decoupling UI and MCP debug tooling
/// from the concrete `VoiceTransport` (LiveKit SDK or `MockVoiceTransport`).
@MainActor
public final class MumboSessionController {
    public static let maxEventLogCapacity = 256

    public let platform: String
    public var apiClient: MumboAPIClient?
    public let transport: any VoiceTransport

    public private(set) var serverInfo: MumboServerInfo?
    public private(set) var channels: [MumboChannel]
    public private(set) var selectedChannelID: String?
    public private(set) var identity: String?
    public private(set) var eventLog: [MumboClientDebugEvent] = []

    private var nextEventID: UInt64 = 1
    private let isoFormatter: ISO8601DateFormatter

    public init(
        platform: String = "apple",
        apiClient: MumboAPIClient? = nil,
        transport: any VoiceTransport,
        channels: [MumboChannel] = []
    ) {
        self.platform = platform
        self.apiClient = apiClient
        self.transport = transport
        self.channels = channels
        self.isoFormatter = ISO8601DateFormatter()
        let existingSwitchHandler = transport.onChannelSwitchRequested
        transport.onChannelSwitchRequested = { [weak self] command in
            existingSwitchHandler?(command)
            self?.handleChannelSwitch(command)
        }
        recordEvent(type: "session_initialized", summary: "MumboSessionController ready")
    }

    public var connectionState: VoiceConnectionState {
        transport.connectionState
    }

    public var isMuted: Bool {
        transport.isMuted
    }

    public var isDeafened: Bool {
        transport.isDeafened
    }

    public var participants: [MumboParticipant] {
        transport.participants
    }

    public var currentMediaQoS: MediaQoSSnapshot? {
        transport.currentMediaQoS
    }

    public func fetchMediaQoS() async -> MediaQoSSnapshot? {
        await transport.fetchMediaQoS()
    }

    public func refreshFromServer() async throws {
        guard let apiClient else {
            throw MumboAPIError.invalidURL("No MumboAPIClient configured")
        }
        async let infoTask = apiClient.fetchServerInfo()
        async let channelsTask = apiClient.listChannels()
        let (info, fetchedChannels) = try await (infoTask, channelsTask)
        self.serverInfo = info
        self.channels = fetchedChannels
        recordEvent(
            type: "server_refreshed",
            summary: "Loaded \(fetchedChannels.count) channels from server",
            data: [
                "channel_count": .int(fetchedChannels.count),
                "server_name": .string(info.name)
            ]
        )
    }

    @discardableResult
    public func selectChannel(id: String) -> Bool {
        if !channels.isEmpty, !channels.contains(where: { $0.id == id }) {
            return false
        }
        selectedChannelID = id
        recordEvent(
            type: "channel_selected",
            summary: id,
            data: ["channel_id": .string(id)]
        )
        return true
    }

    public func joinChannel(
        id: String,
        identity: String,
        displayName: String = "",
        metadata: String = ""
    ) async throws -> JoinTokenResponse {
        guard let apiClient else {
            throw MumboAPIError.invalidURL("No MumboAPIClient configured")
        }
        let join = try await apiClient.requestJoinToken(
            channelID: id,
            request: JoinTokenRequest(
                identity: identity,
                displayName: displayName,
                metadata: metadata
            )
        )
        try await connect(using: join)
        return join
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        selectedChannelID = joinToken.channelID
        identity = joinToken.identity
        try await transport.connect(using: joinToken)
        // Never record the raw JWT token in debug events.
        recordEvent(
            type: "connected",
            summary: joinToken.roomName,
            data: [
                "channel_id": .string(joinToken.channelID),
                "room_name": .string(joinToken.roomName),
                "identity": .string(joinToken.identity)
            ]
        )
    }

    public func disconnect() async {
        await transport.disconnect()
        recordEvent(type: "disconnected", summary: "voice transport disconnected")
    }

    /// Updates active channel state and emits a redacted debug event when the
    /// transport accepts a server-originated `mumbo.channel.switch` RPC command.
    public func handleChannelSwitch(_ command: ChannelSwitchCommand) {
        selectedChannelID = command.targetChannelID
        // Never record the raw JWT token in debug events or logs.
        var data: [String: JSONValue] = [
            "request_id": .string(command.requestID),
            "source_room": .string(command.sourceRoom),
            "target_channel_id": .string(command.targetChannelID),
            "target_room_name": .string(command.targetRoomName)
        ]
        if let reason = command.reason, !reason.isEmpty {
            data["reason"] = .string(reason)
        }
        recordEvent(
            type: "channel_switch_requested",
            summary: command.targetRoomName,
            data: data
        )
    }

    public func setMuted(_ muted: Bool) async throws {
        try await transport.setMuted(muted)
        recordEvent(
            type: "audio_state_changed",
            summary: "muted=\(transport.isMuted), deafened=\(transport.isDeafened)",
            data: [
                "is_muted": .bool(transport.isMuted),
                "is_deafened": .bool(transport.isDeafened)
            ]
        )
    }

    public func setDeafened(_ deafened: Bool) async throws {
        try await transport.setDeafened(deafened)
        recordEvent(
            type: "audio_state_changed",
            summary: "muted=\(transport.isMuted), deafened=\(transport.isDeafened)",
            data: [
                "is_muted": .bool(transport.isMuted),
                "is_deafened": .bool(transport.isDeafened)
            ]
        )
    }

    public func syncChannels(_ newChannels: [MumboChannel]) {
        channels = newChannels
        recordEvent(
            type: "channels_synced",
            summary: "Synced \(newChannels.count) channels",
            data: ["channel_count": .int(newChannels.count)]
        )
    }

    public func upsertParticipant(_ participant: MumboParticipant) {
        if let mock = transport as? MockVoiceTransport {
            var current = mock.participants
            if let idx = current.firstIndex(where: { $0.id == participant.id }) {
                current[idx] = participant
            } else {
                current.append(participant)
            }
            mock.participants = current
            recordEvent(
                type: "participant_upserted",
                summary: participant.id,
                data: [
                    "id": .string(participant.id),
                    "channel_id": .string(participant.channelID)
                ]
            )
        }
    }

    @discardableResult
    public func removeParticipant(id: String) -> Bool {
        guard let mock = transport as? MockVoiceTransport else {
            return false
        }
        let before = mock.participants.count
        mock.participants.removeAll(where: { $0.id == id })
        let removed = mock.participants.count != before
        recordEvent(
            type: "participant_removed",
            summary: id,
            data: ["id": .string(id), "removed": .bool(removed)]
        )
        return removed
    }

    public func recordEvent(
        type: String,
        summary: String,
        data: [String: JSONValue]? = nil
    ) {
        let ev = MumboClientDebugEvent(
            id: nextEventID,
            timestampISO8601: isoFormatter.string(from: Date()),
            type: type,
            summary: summary,
            data: data
        )
        nextEventID += 1
        if eventLog.count >= Self.maxEventLogCapacity {
            eventLog.removeFirst()
        }
        eventLog.append(ev)
    }

    public func connectionStateJSON() -> JSONValue {
        switch connectionState {
        case .disconnected:
            return .object(["status": .string("disconnected")])
        case let .connecting(roomName):
            return .object(["status": .string("connecting"), "room_name": .string(roomName)])
        case let .connected(roomName):
            return .object(["status": .string("connected"), "room_name": .string(roomName)])
        case let .failed(message):
            return .object(["status": .string("failed"), "message": .string(message)])
        }
    }

    public func stateSnapshotJSON() -> JSONValue {
        .object([
            "platform": .string(platform),
            "server_url": apiClient.map { .string($0.baseURL.absoluteString) } ?? .null,
            "connection_state": connectionStateJSON(),
            "selected_channel_id": selectedChannelID.map(JSONValue.string) ?? .null,
            "identity": identity.map(JSONValue.string) ?? .null,
            "is_muted": .bool(isMuted),
            "is_deafened": .bool(isDeafened),
            "channel_count": .int(channels.count),
            "participant_count": .int(participants.count),
            "event_count": .int(eventLog.count)
        ])
    }
}
