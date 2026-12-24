import Combine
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
    public private(set) var transmitMode: String = "vad"
    public private(set) var isTransmitting: Bool = false
    public private(set) var chatMessages: [[String: JSONValue]] = []
    public private(set) var participantAudio: [String: [String: JSONValue]] = [:]
    public private(set) var inputDevices: [[String: JSONValue]] = [
        ["id": .string("default-input"), "name": .string("System Default Microphone"), "kind": .string("input")],
        ["id": .string("loopback-input"), "name": .string("Loopback Virtual Mic"), "kind": .string("input")]
    ]
    public private(set) var outputDevices: [[String: JSONValue]] = [
        ["id": .string("default-output"), "name": .string("System Default Speaker"), "kind": .string("output")],
        ["id": .string("loopback-output"), "name": .string("Loopback Virtual Output"), "kind": .string("output")]
    ]
    public private(set) var selectedInputDeviceID: String? = "default-input"
    public private(set) var selectedOutputDeviceID: String? = "default-output"
    public private(set) var bookmarks: [[String: JSONValue]] = []
    public private(set) var eventLog: [MumboClientDebugEvent] = []
    public var audioRackAdapter: (any MumboAudioRackMCPAdapter)?
    private var nextChatID: UInt64 = 1

    private var nextEventID: UInt64 = 1
    private let isoFormatter: ISO8601DateFormatter
    private weak var boundStore: MumboSessionStore?
    private var storeBinding: AnyCancellable?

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

    /// Keeps this controller synchronized with a live `MumboSessionStore` for
    /// `apiClient`, `serverInfo`, `channels`, `selectedChannelID`, and `identity`.
    public func bind(to store: MumboSessionStore) {
        unbindStore()
        boundStore = store
        storeBinding = Publishers.CombineLatest(
            Publishers.CombineLatest4(
                store.$apiClient,
                store.$serverInfo,
                store.$channels,
                store.$activeChannelID
            ),
            store.$activeBookmark
        )
        .sink { [weak self] quad, bookmark in
            guard let self else { return }
            let (apiClient, serverInfo, channels, activeChannelID) = quad
            self.syncFromStore(
                apiClient: apiClient,
                serverInfo: serverInfo,
                channels: channels,
                selectedChannelID: activeChannelID,
                identity: bookmark?.identity
            )
        }
    }

    public func unbindStore() {
        storeBinding?.cancel()
        storeBinding = nil
        boundStore = nil
    }

    public func syncFromStore(
        apiClient: MumboAPIClient?,
        serverInfo: MumboServerInfo?,
        channels: [MumboChannel],
        selectedChannelID: String?,
        identity: String?
    ) {
        let changed = self.apiClient?.baseURL != apiClient?.baseURL
            || self.serverInfo != serverInfo
            || self.channels != channels
            || self.selectedChannelID != selectedChannelID
            || self.identity != identity
        self.apiClient = apiClient
        self.serverInfo = serverInfo
        self.channels = channels
        self.selectedChannelID = selectedChannelID
        self.identity = identity
        if changed {
            recordEvent(
                type: "store_synced",
                summary: serverInfo?.name ?? "disconnected",
                data: [
                    "connected": .bool(apiClient != nil),
                    "channel_count": .int(channels.count),
                    "selected_channel_id": selectedChannelID.map(JSONValue.string) ?? .null,
                    "identity": identity.map(JSONValue.string) ?? .null
                ]
            )
        }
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
        boundStore?.applyRefreshedServerState(
            expectedBaseURL: apiClient.baseURL,
            serverInfo: info,
            channels: fetchedChannels
        )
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
        if boundStore != nil, transport.connectionState != .disconnected {
            await transport.disconnect()
        }
        try await connect(using: join)
        return join
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        selectedChannelID = joinToken.channelID
        identity = joinToken.identity
        try await transport.connect(using: joinToken)
        boundStore?.applyJoinedChannel(channelID: joinToken.channelID)
        selectedChannelID = joinToken.channelID
        identity = joinToken.identity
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

    public func setTransmitMode(_ mode: String, transmitting: Bool? = nil) {
        transmitMode = mode
        if let transmitting {
            isTransmitting = transmitting
        } else if mode == "vad" {
            isTransmitting = false
        }
        recordEvent(
            type: "transmit_mode_changed",
            summary: mode,
            data: ["transmit_mode": .string(mode), "is_transmitting": .bool(isTransmitting)]
        )
    }

    public func sendChat(channelID: String?, text: String, sender: String?, transportMode: String) -> [String: JSONValue] {
        let resolvedChannel = channelID.flatMap { $0.isEmpty ? nil : $0 } ?? selectedChannelID ?? "root"
        let resolvedSender = sender.flatMap { $0.isEmpty ? nil : $0 } ?? identity ?? "local-user"
        let msg: [String: JSONValue] = [
            "id": .int(Int(nextChatID)),
            "channel_id": .string(resolvedChannel),
            "sender": .string(resolvedSender),
            "text": .string(text),
            "transport_mode": .string(transportMode),
            "timestamp": .string(isoFormatter.string(from: Date()))
        ]
        nextChatID += 1
        if chatMessages.count >= Self.maxEventLogCapacity {
            chatMessages.removeFirst()
        }
        chatMessages.append(msg)
        recordEvent(
            type: "chat_sent",
            summary: resolvedChannel,
            data: ["channel_id": .string(resolvedChannel), "transport_mode": .string(transportMode)]
        )
        return msg
    }

    public func setParticipantAudio(participantID: String, localMuted: Bool?, localVolume: Double?) -> [String: JSONValue] {
        var entry = participantAudio[participantID] ?? ["local_muted": .bool(false), "local_volume": .double(1.0)]
        if let localMuted {
            entry["local_muted"] = .bool(localMuted)
        }
        if let localVolume {
            entry["local_volume"] = .double(max(0.0, min(2.0, localVolume)))
        }
        participantAudio[participantID] = entry
        recordEvent(
            type: "participant_audio_updated",
            summary: participantID,
            data: entry
        )
        var out = entry
        out["participant_id"] = .string(participantID)
        return out
    }

    public func selectAudioDevice(kind: String, deviceID: String) -> Bool {
        if kind == "input" {
            guard inputDevices.contains(where: { $0["id"]?.stringValue == deviceID }) else { return false }
            selectedInputDeviceID = deviceID
        } else if kind == "output" {
            guard outputDevices.contains(where: { $0["id"]?.stringValue == deviceID }) else { return false }
            selectedOutputDeviceID = deviceID
        } else {
            return false
        }
        recordEvent(type: "audio_device_selected", summary: deviceID, data: ["kind": .string(kind), "device_id": .string(deviceID)])
        return true
    }

    public func addBookmark(id: String?, name: String?, baseURL: String, identity: String, displayName: String?) -> [String: JSONValue] {
        let resolvedID = id.flatMap { $0.isEmpty ? nil : $0 } ?? "bm-\(bookmarks.count + 1)"
        let bm: [String: JSONValue] = [
            "id": .string(resolvedID),
            "name": .string(name.flatMap { $0.isEmpty ? nil : $0 } ?? baseURL),
            "base_url": .string(baseURL),
            "identity": .string(identity),
            "display_name": .string(displayName.flatMap { $0.isEmpty ? nil : $0 } ?? identity)
        ]
        if let idx = bookmarks.firstIndex(where: { $0["id"]?.stringValue == resolvedID }) {
            bookmarks[idx] = bm
        } else {
            bookmarks.append(bm)
        }
        return bm
    }

    @discardableResult
    public func removeBookmark(id: String) -> Bool {
        let before = bookmarks.count
        bookmarks.removeAll(where: { $0["id"]?.stringValue == id })
        return bookmarks.count != before
    }

    public func audioStateJSON() -> JSONValue {
        .object([
            "transmit_mode": .string(transmitMode),
            "is_transmitting": .bool(isTransmitting),
            "input_devices": .array(inputDevices.map(JSONValue.object)),
            "output_devices": .array(outputDevices.map(JSONValue.object)),
            "selected_input_device_id": selectedInputDeviceID.map(JSONValue.string) ?? .null,
            "selected_output_device_id": selectedOutputDeviceID.map(JSONValue.string) ?? .null,
            "participant_audio": .object(participantAudio.mapValues(JSONValue.object))
        ])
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
            "transmit_mode": .string(transmitMode),
            "is_transmitting": .bool(isTransmitting),
            "channel_count": .int(channels.count),
            "participant_count": .int(participants.count),
            "chat_count": .int(chatMessages.count),
            "bookmark_count": .int(bookmarks.count),
            "event_count": .int(eventLog.count)
        ])
    }
}

/// Optional adapter exposing Apple DAW Audio Unit rack state and controls to MCP
/// without coupling `MumboCore` to `MumboUI` or `AVFoundation`.
@MainActor
public protocol MumboAudioRackMCPAdapter: AnyObject {
    func audioRackSnapshotJSON() -> JSONValue
    func configureAudioRack(args: [String: JSONValue]) throws -> JSONValue
}
