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
    var audioProcessingConfig: AudioProcessingConfig { get }
    var currentMediaQoS: MediaQoSSnapshot? { get }
    var onStateChange: (() -> Void)? { get set }
    var onChatMessageReceived: ((MumboChatMessage) -> Void)? { get set }

    func connect(using joinToken: JoinTokenResponse) async throws
    func disconnect() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
    func selectInputDevice(id: String) async throws
    func selectOutputDevice(id: String) async throws
    func setParticipantVolume(id: String, volume: Double) async
    func setParticipantLocalMuted(id: String, muted: Bool) async
    func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws
    func setNoiseCancellationProvider(_ provider: (any NoiseCancellationProvider)?) async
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
    public private(set) var audioProcessingConfig: AudioProcessingConfig = .preset(.voice)
    public private(set) var noiseCancellationProvider: (any NoiseCancellationProvider)?
    public private(set) var appliedAudioProcessingConfigs: [AudioProcessingConfig] = []
    public private(set) var microphoneCaptureActivatedCount: Int = 0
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

    public private(set) var lastJoinToken: JoinTokenResponse?
    public private(set) var connectCallCount: Int = 0
    public private(set) var disconnectCallCount: Int = 0
    public private(set) var participantVolumes: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDs: Set<String> = []
    public private(set) var participantVolumesAtLastConnect: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDsAtLastConnect: Set<String> = []
    public private(set) var sentChatMessages: [String] = []

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        connectCallCount += 1
        microphoneCaptureActivatedCount += 1
        let resolvedConfig = audioProcessingConfig.resolved(for: joinToken)
        audioProcessingConfig = resolvedConfig
        appliedAudioProcessingConfigs.append(resolvedConfig)
        participantVolumesAtLastConnect = participantVolumes
        locallyMutedParticipantIDsAtLastConnect = locallyMutedParticipantIDs
        connectionState = .connecting(roomName: joinToken.roomName)
        lastJoinToken = joinToken
        connectionState = .connected(roomName: joinToken.roomName)
    }

    public func disconnect() async {
        disconnectCallCount += 1
        lastJoinToken = nil
        localAudioLevel = 0.0
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()
        connectionState = .disconnected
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

    public func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws {
        let normalized = config.normalized()
        audioProcessingConfig = normalized
        appliedAudioProcessingConfigs.append(normalized)
        onStateChange?()
    }

    public func setNoiseCancellationProvider(_ provider: (any NoiseCancellationProvider)?) async {
        if let provider, provider.isCloudOnly && !provider.isAvailable {
            noiseCancellationProvider = nil
        } else {
            noiseCancellationProvider = provider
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
