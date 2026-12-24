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
    var connectionOptions: VoiceConnectionOptions { get set }
    var currentMediaQoS: MediaQoSSnapshot? { get }
    var e2eeState: MumboE2EEState { get }
    var e2eeConfiguration: MumboE2EEConfiguration { get }
    var e2eeKeyIndex: Int32 { get }
    var e2eeEpoch: UInt64 { get }
    var onStateChange: (() -> Void)? { get set }
    var onChatMessageReceived: ((MumboChatMessage) -> Void)? { get set }
    var onChannelSwitchRequested: ((ChannelSwitchCommand) -> Void)? { get set }
    var onTextStreamReceived: ((MumboTextMessage) -> Void)? { get set }
    var onByteStreamReceived: ((MumboByteStreamMessage) -> Void)? { get set }
    var onTelemetryFrameReceived: ((MumboTelemetryFrame) -> Void)? { get set }
    var onE2EEStateChange: ((MumboE2EEState) -> Void)? { get set }
    var onE2EEKeyRotation: ((MumboE2EEKeyRotationEvent) -> Void)? { get set }
    var onE2EEDecryptionFailure: ((MumboE2EEDecryptionFailureEvent) -> Void)? { get set }
    var chatTransportMode: MumboChatTransportMode { get set }

    func connect(using joinToken: JoinTokenResponse) async throws
    func disconnect() async
    func configureE2EE(_ configuration: MumboE2EEConfiguration, initialKey: MumboE2EEKeyMaterial?) async throws
    func rotateE2EEKey(keyData: Data, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent
    func ratchetE2EEKey(participantIdentity: String?, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent
    func clearE2EEKeys() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
    func selectInputDevice(id: String) async throws
    func selectOutputDevice(id: String) async throws
    func setParticipantVolume(id: String, volume: Double) async
    func setParticipantLocalMuted(id: String, muted: Bool) async
    func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws
    func setNoiseCancellationProvider(_ provider: (any NoiseCancellationProvider)?) async
    func sendChatMessage(_ text: String) async throws
    func sendTextStream(
        _ text: String,
        topic: String,
        operation: MumboTextMessage.Operation,
        generated: Bool,
        destinationIdentities: [String]
    ) async throws
    func sendByteStream(
        _ data: Data,
        topic: String,
        name: String?,
        mimeType: String,
        destinationIdentities: [String]
    ) async throws
    func publishTelemetryFrame(_ payload: Data, trackName: String, timestampMs: UInt64?) async throws
    func registerRPCHandler(method: String, handler: @escaping MumboRPCHandler) async throws
    func unregisterRPCHandler(method: String) async
    func performRPC(
        destinationIdentity: String,
        method: String,
        payload: String,
        responseTimeout: TimeInterval
    ) async throws -> String
    func fetchConnectionStats() async -> MumboConnectionStats?
    func fetchMediaQoS() async -> MediaQoSSnapshot?
}

public extension VoiceTransport {
    func fetchMediaQoS() async -> MediaQoSSnapshot? {
        currentMediaQoS
    }

    func rotateE2EEKey(keyData: Data) async throws -> MumboE2EEKeyRotationEvent {
        try await rotateE2EEKey(keyData: keyData, keyIndex: nil)
    }

    func ratchetE2EEKey() async throws -> MumboE2EEKeyRotationEvent {
        try await ratchetE2EEKey(participantIdentity: nil, keyIndex: nil)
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
    public var onTextStreamReceived: ((MumboTextMessage) -> Void)?
    public var onByteStreamReceived: ((MumboByteStreamMessage) -> Void)?
    public var onTelemetryFrameReceived: ((MumboTelemetryFrame) -> Void)?
    public var onE2EEStateChange: ((MumboE2EEState) -> Void)?
    public var onE2EEKeyRotation: ((MumboE2EEKeyRotationEvent) -> Void)?
    public var onE2EEDecryptionFailure: ((MumboE2EEDecryptionFailureEvent) -> Void)?
    public var chatTransportMode: MumboChatTransportMode = .textStream

    public private(set) var e2eeState: MumboE2EEState = .disabled {
        didSet {
            if e2eeState != oldValue {
                onE2EEStateChange?(e2eeState)
            }
            onStateChange?()
        }
    }
    public private(set) var e2eeConfiguration: MumboE2EEConfiguration = .disabled
    public private(set) var e2eeKeyIndex: Int32 = 0
    public private(set) var e2eeEpoch: UInt64 = 0
    public private(set) var e2eeRotationEvents: [MumboE2EEKeyRotationEvent] = []
    public private(set) var e2eeDecryptionFailures: [MumboE2EEDecryptionFailureEvent] = []
    private var activeE2EEKeyMaterial: MumboE2EEKeyMaterial?

    public var hasRetainedE2EEKeyMaterial: Bool {
        guard let material = activeE2EEKeyMaterial else { return false }
        return !material.isZeroized
    }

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
    public private(set) var sentTextStreams: [MumboTextMessage] = []
    public private(set) var sentByteStreams: [MumboByteStreamMessage] = []
    public private(set) var publishedTelemetryFrames: [MumboTelemetryFrame] = []
    public private(set) var registeredRPCMethods: [String: MumboRPCHandler] = [:]
    public var mockRPCHandler: ((String, String, String, TimeInterval) async throws -> String)?
    public var mockRPCError: Error?

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        connectionGeneration &+= 1
        connectCallCount += 1
        microphoneCaptureActivatedCount += 1
        let resolvedConfig = audioProcessingConfig.resolved(for: joinToken)
        audioProcessingConfig = resolvedConfig
        appliedAudioProcessingConfigs.append(resolvedConfig)
        participantVolumesAtLastConnect = participantVolumes
        locallyMutedParticipantIDsAtLastConnect = locallyMutedParticipantIDs
        connectionState = .connecting(roomName: joinToken.roomName)
        lastJoinToken = joinToken

        let effectiveE2EE: MumboE2EEConfiguration
        if joinToken.isE2EEEnabled {
            effectiveE2EE = e2eeConfiguration.enabled
                ? e2eeConfiguration.normalized()
                : MumboE2EEConfiguration.forMode(joinToken.effectiveE2EEMode)
        } else if e2eeConfiguration.enabled, joinToken.e2eeEnabled != false {
            effectiveE2EE = e2eeConfiguration.normalized()
        } else {
            effectiveE2EE = .disabled
        }
        e2eeConfiguration = effectiveE2EE
        if effectiveE2EE.enabled {
            if let key = activeE2EEKeyMaterial, !key.isZeroized {
                e2eeKeyIndex = key.keyIndex
                e2eeEpoch = key.epoch
                e2eeState = .active
            } else {
                e2eeKeyIndex = 0
                e2eeEpoch = 0
                e2eeState = .keyMismatch
            }
        } else {
            e2eeKeyIndex = 0
            e2eeEpoch = 0
            e2eeState = .disabled
        }

        connectionState = .connected(roomName: joinToken.roomName)
    }

    public func disconnect() async {
        connectionGeneration &+= 1
        disconnectCallCount += 1
        lastJoinToken = nil
        localAudioLevel = 0.0
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()
        await clearE2EEKeys()
        connectionState = .disconnected
    }

    public func configureE2EE(_ configuration: MumboE2EEConfiguration, initialKey: MumboE2EEKeyMaterial?) async throws {
        let normalized = configuration.normalized()
        guard normalized.enabled else {
            e2eeConfiguration = .disabled
            await clearE2EEKeys()
            return
        }
        if let initialKey {
            guard !initialKey.isZeroized else {
                throw MumboE2EEError.keyZeroized
            }
            guard initialKey.keyByteCount >= normalized.keySize.byteCount else {
                throw MumboE2EEError.invalidKeyLength(
                    expectedMinimum: normalized.keySize.byteCount,
                    actual: initialKey.keyByteCount
                )
            }
            activeE2EEKeyMaterial?.zeroize()
            activeE2EEKeyMaterial = initialKey
            e2eeKeyIndex = MumboE2EEKeyMaterial.normalizedIndex(initialKey.keyIndex, ringSize: normalized.keyRingSize)
            e2eeEpoch = initialKey.epoch
        }
        e2eeConfiguration = normalized
        if case .connected = connectionState {
            e2eeState = hasRetainedE2EEKeyMaterial ? .active : .keyMismatch
        } else {
            e2eeState = .disabled
        }
    }

    @discardableResult
    public func rotateE2EEKey(keyData: Data, keyIndex: Int32? = nil) async throws -> MumboE2EEKeyRotationEvent {
        let config = e2eeConfiguration.normalized()
        guard config.enabled else {
            throw MumboE2EEError.notEnabled
        }
        let requiredBytes = config.keySize.byteCount
        guard keyData.count >= requiredBytes else {
            throw MumboE2EEError.invalidKeyLength(expectedMinimum: requiredBytes, actual: keyData.count)
        }
        let targetIndex = MumboE2EEKeyMaterial.normalizedIndex(keyIndex ?? (e2eeKeyIndex &+ 1), ringSize: config.keyRingSize)
        var bytes = [UInt8](keyData)
        defer { MumboE2EEKeyMaterial.secureZero(&bytes) }

        if let existing = activeE2EEKeyMaterial {
            let result = try existing.replaceKey(with: bytes, keyIndex: targetIndex, expectedMinimumLength: requiredBytes)
            e2eeKeyIndex = result.keyIndex
            e2eeEpoch = result.epoch
        } else {
            let nextEpoch = e2eeEpoch &+ 1
            activeE2EEKeyMaterial = try MumboE2EEKeyMaterial(
                keyBytes: bytes,
                keyIndex: targetIndex,
                epoch: nextEpoch,
                mode: config.mode,
                keyRingSize: config.keyRingSize
            )
            e2eeKeyIndex = targetIndex
            e2eeEpoch = nextEpoch
        }

        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            mode: config.mode,
            participantIdentity: lastJoinToken?.identity
        )
        e2eeRotationEvents.append(event)
        onE2EEKeyRotation?(event)
        return event
    }

    @discardableResult
    public func ratchetE2EEKey(participantIdentity: String? = nil, keyIndex: Int32? = nil) async throws -> MumboE2EEKeyRotationEvent {
        let config = e2eeConfiguration.normalized()
        guard config.enabled else {
            throw MumboE2EEError.notEnabled
        }
        guard let material = activeE2EEKeyMaterial, !material.isZeroized else {
            throw MumboE2EEError.missingKeyMaterial
        }
        let targetIndex = MumboE2EEKeyMaterial.normalizedIndex(keyIndex ?? e2eeKeyIndex, ringSize: config.keyRingSize)
        let nextEpoch = try material.ratchetForward()
        e2eeKeyIndex = targetIndex
        e2eeEpoch = nextEpoch

        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            mode: config.mode,
            participantIdentity: participantIdentity ?? lastJoinToken?.identity
        )
        e2eeRotationEvents.append(event)
        onE2EEKeyRotation?(event)
        return event
    }

    public func clearE2EEKeys() async {
        activeE2EEKeyMaterial?.zeroize()
        activeE2EEKeyMaterial = nil
        e2eeConfiguration = .disabled
        e2eeKeyIndex = 0
        e2eeEpoch = 0
        e2eeState = .disabled
    }

    /// Simulates an E2EE state transition offline with optional generation isolation.
    @discardableResult
    public func simulateE2EEState(_ state: MumboE2EEState, forGeneration generation: UInt64? = nil) -> Bool {
        if let generation, generation != connectionGeneration {
            return false
        }
        e2eeState = state
        return true
    }

    /// Simulates an undecryptable frame or data payload failure with optional generation isolation.
    @discardableResult
    public func simulateE2EEDecryptionFailure(
        participantIdentity: String? = nil,
        trackSID: String? = nil,
        source: MumboE2EEDecryptionFailureEvent.Source = .media,
        reason: String = "decryption_failed",
        forGeneration generation: UInt64? = nil
    ) -> Bool {
        if let generation, generation != connectionGeneration {
            return false
        }
        let event = MumboE2EEDecryptionFailureEvent(
            participantIdentity: participantIdentity,
            trackSID: trackSID,
            source: source,
            reason: reason
        )
        e2eeDecryptionFailures.append(event)
        if e2eeConfiguration.enabled {
            e2eeState = (reason == "encryption_failed" || reason == "internal_error") ? .error : .keyMismatch
        }
        onE2EEDecryptionFailure?(event)
        return true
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
        let effectiveMuted = isDeafened ? true : muted
        isMuted = effectiveMuted
        if effectiveMuted {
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
        let senderID = lastJoinToken?.identity ?? "local"
        let senderName = lastJoinToken?.displayName ?? "Local User"
        let channelID = lastJoinToken?.channelID ?? "root"
        if chatTransportMode == .textStream {
            let textMsg = MumboTextMessage(
                topic: MumboRealtimeTopics.textChat,
                senderID: senderID,
                senderName: senderName,
                channelID: channelID,
                body: text
            )
            sentTextStreams.append(textMsg)
            onTextStreamReceived?(textMsg)
            onChatMessageReceived?(textMsg.asChatMessage())
            return
        }
        let message = MumboChatMessage(
            senderID: senderID,
            senderName: senderName,
            channelID: channelID,
            body: text
        )
        onChatMessageReceived?(message)
    }

    public func sendTextStream(
        _ text: String,
        topic: String = MumboRealtimeTopics.textChat,
        operation: MumboTextMessage.Operation = .create,
        generated: Bool = false,
        destinationIdentities: [String] = []
    ) async throws {
        guard MumboRealtimeTopics.isValidTextTopic(topic) else {
            throw MumboStreamError.invalidTopic(topic)
        }
        let senderID = lastJoinToken?.identity ?? "local"
        let senderName = lastJoinToken?.displayName ?? "Local User"
        let channelID = lastJoinToken?.channelID ?? "root"
        let message = MumboTextMessage(
            topic: topic,
            senderID: senderID,
            senderName: senderName,
            channelID: channelID,
            body: text,
            operation: operation,
            generated: generated
        )
        _ = try message.encodedPayload()
        sentTextStreams.append(message)
        onTextStreamReceived?(message)
        if topic == MumboRealtimeTopics.textChat {
            onChatMessageReceived?(message.asChatMessage())
        }
    }

    public func sendByteStream(
        _ data: Data,
        topic: String = MumboRealtimeTopics.bytesPreset,
        name: String? = nil,
        mimeType: String = "application/octet-stream",
        destinationIdentities: [String] = []
    ) async throws {
        guard MumboRealtimeTopics.isValidByteTopic(topic) else {
            throw MumboStreamError.invalidTopic(topic)
        }
        guard data.count <= MumboStreamLimits.maxByteStreamBytes else {
            throw MumboStreamError.payloadTooLarge(limit: MumboStreamLimits.maxByteStreamBytes, actual: data.count)
        }
        let message = MumboByteStreamMessage(
            id: UUID().uuidString,
            topic: topic,
            senderID: lastJoinToken?.identity ?? "local",
            senderName: lastJoinToken?.displayName ?? "Local User",
            channelID: lastJoinToken?.channelID ?? "root",
            name: name,
            mimeType: mimeType,
            data: data
        )
        sentByteStreams.append(message)
        onByteStreamReceived?(message)
    }

    public func publishTelemetryFrame(
        _ payload: Data,
        trackName: String = MumboRealtimeTopics.telemetryAudioLevel,
        timestampMs: UInt64? = nil
    ) async throws {
        guard MumboRealtimeTopics.isValidTelemetryTopic(trackName) else {
            throw MumboStreamError.invalidTopic(trackName)
        }
        guard payload.count <= MumboStreamLimits.maxDataTrackFrameBytes else {
            throw MumboStreamError.payloadTooLarge(limit: MumboStreamLimits.maxDataTrackFrameBytes, actual: payload.count)
        }
        let ts = timestampMs ?? UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let frame = MumboTelemetryFrame(
            topic: trackName,
            senderID: lastJoinToken?.identity ?? "local",
            channelID: lastJoinToken?.channelID ?? "root",
            timestampMs: ts,
            payload: payload
        )
        publishedTelemetryFrames.append(frame)
        onTelemetryFrameReceived?(frame)
    }

    public func registerRPCHandler(method: String, handler: @escaping MumboRPCHandler) async throws {
        guard MumboRealtimeTopics.isValidRPCMethod(method) else {
            throw MumboStreamError.invalidTopic(method)
        }
        registeredRPCMethods[method] = handler
    }

    public func unregisterRPCHandler(method: String) async {
        registeredRPCMethods.removeValue(forKey: method)
    }

    public func performRPC(
        destinationIdentity: String,
        method: String,
        payload: String,
        responseTimeout: TimeInterval = MumboStreamLimits.defaultRPCTimeoutSeconds
    ) async throws -> String {
        let dest = destinationIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dest.isEmpty else {
            throw MumboStreamError.emptyDestination
        }
        guard MumboRealtimeTopics.isValidRPCMethod(method) else {
            throw MumboStreamError.invalidTopic(method)
        }
        let payloadBytes = payload.utf8.count
        guard payloadBytes <= MumboStreamLimits.maxRPCPayloadBytes else {
            throw MumboStreamError.payloadTooLarge(limit: MumboStreamLimits.maxRPCPayloadBytes, actual: payloadBytes)
        }
        guard case .connected = connectionState else {
            throw MumboStreamError.notConnected
        }
        if let mockRPCError {
            throw mockRPCError
        }
        if let mockRPCHandler {
            return try await mockRPCHandler(dest, method, payload, responseTimeout)
        }
        guard let handler = registeredRPCMethods[method] else {
            throw MumboStreamError.rpcUnsupportedMethod(method: method)
        }
        let invocation = MumboRPCInvocation(
            requestID: UUID().uuidString,
            method: method,
            callerIdentity: lastJoinToken?.identity ?? "local",
            payload: payload,
            responseTimeout: responseTimeout
        )
        return try await handler(invocation)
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

    /// Simulates an incoming Text Stream message after applying SFU-verified decoding.
    public func emitTextStream(_ text: String, topic: String, senderIdentity: String?, senderName: String?) -> Result<MumboTextMessage, MumboStreamError> {
        let result = MumboTextMessage.decodeRemote(
            text: text,
            topic: topic,
            senderIdentity: senderIdentity,
            senderName: senderName,
            activeChannelID: lastJoinToken?.channelID ?? "root",
            localIdentity: lastJoinToken?.identity
        )
        if case let .success(msg) = result {
            onTextStreamReceived?(msg)
            if msg.topic == MumboRealtimeTopics.textChat {
                onChatMessageReceived?(msg.asChatMessage())
            }
        }
        return result
    }

    /// Simulates an incoming Byte Stream message after applying SFU-verified validation.
    public func emitByteStream(
        id: String = UUID().uuidString,
        topic: String,
        senderIdentity: String?,
        senderName: String?,
        name: String? = nil,
        mimeType: String = "application/octet-stream",
        data: Data,
        attributes: [String: String] = [:]
    ) -> Result<MumboByteStreamMessage, MumboStreamError> {
        let result = MumboByteStreamMessage.buildVerified(
            id: id,
            topic: topic,
            senderIdentity: senderIdentity,
            senderName: senderName,
            activeChannelID: lastJoinToken?.channelID ?? "root",
            localIdentity: lastJoinToken?.identity,
            name: name,
            mimeType: mimeType,
            data: data,
            attributes: attributes
        )
        if case let .success(msg) = result {
            onByteStreamReceived?(msg)
        }
        return result
    }

    /// Simulates an incoming Data Track frame after applying SFU-verified validation.
    public func emitTelemetryFrame(
        payload: Data,
        trackName: String,
        publisherIdentity: String?,
        timestampMs: UInt64? = nil
    ) -> Result<MumboTelemetryFrame, MumboStreamError> {
        let result = MumboTelemetryFrame.decodeRemote(
            payload: payload,
            trackName: trackName,
            publisherIdentity: publisherIdentity,
            activeChannelID: lastJoinToken?.channelID ?? "root",
            localIdentity: lastJoinToken?.identity,
            timestampMs: timestampMs
        )
        if case let .success(frame) = result {
            onTelemetryFrameReceived?(frame)
        }
        return result
    }
}
