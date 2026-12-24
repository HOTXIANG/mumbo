import Foundation

public enum VoiceConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(roomName: String)
    case connected(roomName: String)
    case failed(String)
}

/// Abstraction boundary between Mumbo's SwiftUI client and the underlying voice transport.
/// `LiveKitVoiceTransport` (in `MumboLiveKit`) conforms to this protocol using `livekit/client-sdk-swift`,
/// while unit tests and SwiftUI previews use `MockVoiceTransport` offline.
@MainActor
public protocol VoiceTransport: AnyObject {
    var connectionState: VoiceConnectionState { get }
    var isMuted: Bool { get }
    var isDeafened: Bool { get }
    var localAudioLevel: Float { get }
    var participants: [MumboParticipant] { get }
    var inputDevices: [MumboAudioDevice] { get }
    var outputDevices: [MumboAudioDevice] { get }
    var selectedInputDeviceID: String? { get }
    var selectedOutputDeviceID: String? { get }
    var rackMeterSnapshot: MumboAudioRackMeterSnapshot { get }
    var connectionOptions: VoiceConnectionOptions { get set }
    var currentMediaQoS: MediaQoSSnapshot? { get }
    var onStateChange: (() -> Void)? { get set }
    var onChatMessageReceived: ((MumboChatMessage) -> Void)? { get set }
    var onChannelSwitchRequested: ((ChannelSwitchCommand) -> Void)? { get set }

    func connect(using joinToken: JoinTokenResponse) async throws
    func disconnect() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
    func selectInputDevice(id: String) async throws
    func selectOutputDevice(id: String) async throws
    func setParticipantVolume(id: String, volume: Double) async
    func setParticipantLocalMuted(id: String, muted: Bool) async
    func sendChatMessage(_ text: String) async throws
    func fetchConnectionStats() async -> MumboConnectionStats?
    func fetchMediaQoS() async -> MediaQoSSnapshot?
}

public extension VoiceTransport {
    func fetchMediaQoS() async -> MediaQoSSnapshot? {
        currentMediaQoS
    }
}

/// In-memory `VoiceTransport` implementation for offline tests and previews.
@MainActor
public final class MockVoiceTransport: VoiceTransport {
    public private(set) var connectionState: VoiceConnectionState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var isMuted: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isDeafened: Bool = false {
        didSet { onStateChange?() }
    }
    public var localAudioLevel: Float = 0.0 {
        didSet { onStateChange?() }
    }
    public var participants: [MumboParticipant] = [] {
        didSet { onStateChange?() }
    }
    public var inputDevices: [MumboAudioDevice] = [
        MumboAudioDevice(id: "default-in", name: "Default Microphone", isDefault: true)
    ] {
        didSet { onStateChange?() }
    }
    public var outputDevices: [MumboAudioDevice] = [
        MumboAudioDevice(id: "default-out", name: "Default Speakers", isDefault: true)
    ] {
        didSet { onStateChange?() }
    }
    public private(set) var selectedInputDeviceID: String? = "default-in"
    public private(set) var selectedOutputDeviceID: String? = "default-out"
    public var rackMeterSnapshot: MumboAudioRackMeterSnapshot = .empty
    public var connectionOptions: VoiceConnectionOptions = .default
    public var mockConnectionStats: MumboConnectionStats?
    public var mockMediaQoS: MediaQoSSnapshot?
    public var currentMediaQoS: MediaQoSSnapshot? {
        guard case .connected = connectionState else { return nil }
        if let mockMediaQoS {
            return mockMediaQoS
        }
        return MediaQoSSnapshot(
            connectionQuality: .excellent,
            rttMs: 12.0,
            jitterMs: 1.5,
            packetLossRatio: 0.0,
            bitrateKbps: 64.0,
            audioCodec: "audio/opus",
            transportType: .udp,
            iceState: .connected
        )
    }
    public var onStateChange: (() -> Void)?
    public var onChatMessageReceived: ((MumboChatMessage) -> Void)?
    public var onChannelSwitchRequested: ((ChannelSwitchCommand) -> Void)?

    public private(set) var lastJoinToken: JoinTokenResponse?
    public private(set) var connectCallCount: Int = 0
    public private(set) var disconnectCallCount: Int = 0
    public private(set) var connectionGeneration: UInt64 = 0
    public private(set) var lastSwitchAck: ChannelSwitchAck?
    public private(set) var switchValidator = ChannelSwitchValidator()
    public private(set) var participantVolumes: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDs: Set<String> = []
    public private(set) var participantVolumesAtLastConnect: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDsAtLastConnect: Set<String> = []
    public private(set) var sentChatMessages: [String] = []

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        connectionGeneration &+= 1
        connectCallCount += 1
        participantVolumesAtLastConnect = participantVolumes
        locallyMutedParticipantIDsAtLastConnect = locallyMutedParticipantIDs
        connectionState = .connecting(roomName: joinToken.roomName)
        lastJoinToken = joinToken
        connectionState = .connected(roomName: joinToken.roomName)
    }

    public func disconnect() async {
        connectionGeneration &+= 1
        disconnectCallCount += 1
        lastJoinToken = nil
        localAudioLevel = 0.0
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()
        connectionState = .disconnected
    }

    /// Simulates a stale disconnect callback from a prior room generation.
    /// Returns `false` when ignored due to generation mismatch.
    @discardableResult
    public func simulateDisconnect(forGeneration generation: UInt64) -> Bool {
        guard generation == connectionGeneration else {
            return false
        }
        lastJoinToken = nil
        localAudioLevel = 0.0
        connectionState = .disconnected
        return true
    }

    /// Validates and executes an incoming `mumbo.channel.switch` RPC command offline.
    @discardableResult
    public func simulateIncomingChannelSwitchRPC(
        payload: String,
        callerIdentity: String,
        rpcRequestID: String,
        now: Date = Date()
    ) async -> ChannelSwitchAck {
        guard case let .connected(activeRoomName) = connectionState else {
            let ack = ChannelSwitchAck.rejected(requestID: rpcRequestID, error: .sourceRoomMismatch)
            lastSwitchAck = ack
            return ack
        }
        let localID = lastJoinToken?.identity
        let remoteIDs = Set(participants.filter { !$0.isSelf }.map(\.id))
        do {
            let command = try switchValidator.validate(
                payload: payload,
                callerIdentity: callerIdentity,
                rpcRequestID: rpcRequestID,
                activeRoomName: activeRoomName,
                activeServerURL: lastJoinToken?.url,
                localIdentity: localID,
                remoteParticipantIdentities: remoteIDs,
                now: now
            )
            onChannelSwitchRequested?(command)
            let join = command.asJoinTokenResponse(
                identity: localID ?? "local",
                displayName: lastJoinToken?.displayName ?? localID ?? "local"
            )
            try await connect(using: join)
            let ack = ChannelSwitchAck.accepted(for: command)
            lastSwitchAck = ack
            return ack
        } catch let err as ChannelSwitchValidationError {
            let ack = ChannelSwitchAck.rejected(requestID: rpcRequestID, error: err)
            lastSwitchAck = ack
            return ack
        } catch {
            let ack = ChannelSwitchAck(
                accepted: false,
                requestID: rpcRequestID,
                errorCode: "switch_failed",
                message: "Channel switch failed"
            )
            lastSwitchAck = ack
            return ack
        }
    }

    public func setMuted(_ muted: Bool) async throws {
        isMuted = muted
        if muted {
            localAudioLevel = 0.0
        }
    }

    public func setDeafened(_ deafened: Bool) async throws {
        isDeafened = deafened
        if deafened {
            isMuted = true
            localAudioLevel = 0.0
        }
    }

    public func selectInputDevice(id: String) async throws {
        selectedInputDeviceID = id
        onStateChange?()
    }

    public func selectOutputDevice(id: String) async throws {
        selectedOutputDeviceID = id
        onStateChange?()
    }

    public func setParticipantVolume(id: String, volume: Double) async {
        let clamped = min(2.0, max(0.0, volume))
        participantVolumes[id] = clamped
        if let idx = participants.firstIndex(where: { $0.id == id }) {
            participants[idx].localVolume = clamped
        }
        onStateChange?()
    }

    public func setParticipantLocalMuted(id: String, muted: Bool) async {
        if muted {
            locallyMutedParticipantIDs.insert(id)
        } else {
            locallyMutedParticipantIDs.remove(id)
        }
        if let idx = participants.firstIndex(where: { $0.id == id }) {
            participants[idx].isLocalMuted = muted
        }
        onStateChange?()
    }

    public func sendChatMessage(_ text: String) async throws {
        sentChatMessages.append(text)
        let message = MumboChatMessage(
            senderID: lastJoinToken?.identity ?? "local",
            senderName: lastJoinToken?.displayName ?? "Local User",
            channelID: lastJoinToken?.channelID ?? "root",
            body: text
        )
        onChatMessageReceived?(message)
    }

    public func fetchConnectionStats() async -> MumboConnectionStats? {
        if let mockConnectionStats {
            return mockConnectionStats
        }
        guard case let .connected(roomName) = connectionState else { return nil }
        return MumboConnectionStats(
            serverName: "Mock Server",
            roomName: roomName,
            channelName: lastJoinToken?.channelID ?? "root",
            connectionQuality: "excellent",
            rttMs: 12.0,
            inboundBitrateKbps: 32.0,
            outboundBitrateKbps: 32.0,
            packetsLost: 0,
            jitterMs: 1.5,
            audioCodec: "opus",
            sampleRateHz: rackMeterSnapshot.sampleRateHz,
            activeInputPluginCount: rackMeterSnapshot.activeInputPlugins,
            activeMasterPluginCount: rackMeterSnapshot.activeMasterPlugins
        )
    }

    /// Simulates a real-time transport state change (e.g., speaking indicator update).
    public func emitStateChange() {
        onStateChange?()
    }

    /// Simulates an incoming chat message from a remote participant.
    public func emitChatMessage(_ message: MumboChatMessage) {
        onChatMessageReceived?(message)
    }
}
