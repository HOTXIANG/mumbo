import Foundation

public enum VoiceConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(roomName: String)
    case connected(roomName: String)
    case failed(String)
}

/// Redacted state snapshot of an optional secondary Live-Stream LiveKit room (`mumbo-live-<id>`)
/// connected to an independent media node when `stream_split == true`.
/// Intentionally omits raw JWTs, API keys/secrets, and URL query strings.
public struct SplitStreamRoomState: Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case failed
    }

    public let status: Status
    public let streamNodeID: String?
    public let streamNodeRegion: String?
    public let liveRoomName: String?
    public let errorMessage: String?

    public static let disconnected = SplitStreamRoomState(status: .disconnected)

    public init(
        status: Status,
        streamNodeID: String? = nil,
        streamNodeRegion: String? = nil,
        liveRoomName: String? = nil,
        errorMessage: String? = nil
    ) {
        self.status = status
        self.streamNodeID = streamNodeID
        self.streamNodeRegion = streamNodeRegion
        self.liveRoomName = liveRoomName
        self.errorMessage = errorMessage
    }

    public var badgeLabel: String? {
        guard status != .disconnected else { return nil }
        let region = streamNodeRegion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !region.isEmpty {
            return "Stream · \(region)"
        }
        let node = streamNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !node.isEmpty {
            return "Stream · \(node)"
        }
        return "Stream · Split"
    }
}

/// Channel-level media publishing ACL aligned with `protocol/openapi.yaml` and
/// `server/internal/livekit/grants.go` (`PublishSourcesForChannel`).
/// Defaults strictly to audio-only (`allowScreenShare == false`, `allowVideo == false`).
public struct ChannelMediaACL: Codable, Equatable, Hashable, Sendable {
    public let allowScreenShare: Bool
    public let allowVideo: Bool

    public static let audioOnly = ChannelMediaACL(allowScreenShare: false, allowVideo: false)

    enum CodingKeys: String, CodingKey {
        case allowScreenShare = "allow_screen_share"
        case allowVideo = "allow_video"
    }

    public init(allowScreenShare: Bool = false, allowVideo: Bool = false) {
        self.allowScreenShare = allowScreenShare
        self.allowVideo = allowVideo
    }

    /// Mirrors `VideoGrant.canPublishSources` produced by `mumbo-server`.
    public var allowedPublishSources: [String] {
        var sources = ["microphone"]
        if allowScreenShare {
            sources.append("screen_share")
            sources.append("screen_share_audio")
        }
        if allowVideo {
            sources.append("camera")
        }
        return sources
    }

    /// Returns the stricter intersection of two ACLs (defense in depth between
    /// control-plane channel metadata and live SFU JWT `permissions.canPublishSources`).
    public func intersecting(with other: ChannelMediaACL) -> ChannelMediaACL {
        ChannelMediaACL(
            allowScreenShare: allowScreenShare && other.allowScreenShare,
            allowVideo: allowVideo && other.allowVideo
        )
    }
}

/// Optional non-audio publish source gated by `ChannelMediaACL`.
public enum MediaPublishSource: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case camera
    case screenShare = "screen_share"
}

/// Platform screen capture backend used when screen sharing is explicitly enabled.
public enum ScreenShareCaptureBackend: String, Codable, Equatable, Hashable, Sendable {
    case screenCaptureKit = "screen_capture_kit"
    case replayKitBroadcast = "replay_kit_broadcast"
    case replayKitInApp = "replay_kit_in_app"
    case simulated
}

/// Bandwidth-efficiency defaults applied to optional camera and screen-share tracks.
/// Enables Dynacast, AdaptiveStream, and Simulcast by default.
public struct VideoPublishDefaults: Equatable, Sendable {
    public var dynacast: Bool
    public var adaptiveStream: Bool
    public var simulcast: Bool
    public var screenShareFPS: Int
    public var screenShareMaxBitrateBps: Int
    public var screenShareIncludeAppAudio: Bool
    public var cameraFPS: Int
    public var cameraMaxBitrateBps: Int

    public static let `default` = VideoPublishDefaults()

    public init(
        dynacast: Bool = true,
        adaptiveStream: Bool = true,
        simulcast: Bool = true,
        screenShareFPS: Int = 15,
        screenShareMaxBitrateBps: Int = 2_500_000,
        screenShareIncludeAppAudio: Bool = false,
        cameraFPS: Int = 30,
        cameraMaxBitrateBps: Int = 1_700_000
    ) {
        self.dynacast = dynacast
        self.adaptiveStream = adaptiveStream
        self.simulcast = simulcast
        self.screenShareFPS = max(1, min(60, screenShareFPS))
        self.screenShareMaxBitrateBps = max(100_000, min(20_000_000, screenShareMaxBitrateBps))
        self.screenShareIncludeAppAudio = screenShareIncludeAppAudio
        self.cameraFPS = max(1, min(60, cameraFPS))
        self.cameraMaxBitrateBps = max(100_000, min(10_000_000, cameraMaxBitrateBps))
    }
}

/// LiveKit-independent snapshot of a remote video or screen-share publication.
public struct RemoteVideoTrackInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let participantID: String
    public let source: MediaPublishSource
    public var isSubscribed: Bool
    public var isMuted: Bool
    public var trackName: String?
    public var streamKind: LiveStreamKind?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var hasAudioTrack: Bool
    public var audioTrackID: String?
    public var codec: String?

    public init(
        id: String,
        participantID: String,
        source: MediaPublishSource,
        isSubscribed: Bool = true,
        isMuted: Bool = false,
        trackName: String? = nil,
        streamKind: LiveStreamKind? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Double? = nil,
        hasAudioTrack: Bool = false,
        audioTrackID: String? = nil,
        codec: String? = nil
    ) {
        self.id = id
        self.participantID = participantID
        self.source = source
        self.isSubscribed = isSubscribed
        self.isMuted = isMuted
        self.trackName = trackName
        self.streamKind = streamKind
        self.width = width
        self.height = height
        self.fps = fps
        self.hasAudioTrack = hasAudioTrack
        self.audioTrackID = audioTrackID
        self.codec = codec
    }

    public var resolvedStreamKind: LiveStreamKind {
        if let streamKind { return streamKind }
        return source == .screenShare ? .screenShare : .camera
    }

    public var resolutionBadge: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        if let fps, fps >= 1 {
            return "\(height)p\(Int(fps.rounded()))"
        }
        return "\(width)×\(height)"
    }
}

/// Redacted errors thrown when optional screen sharing or video operations fail or violate ACLs.
public enum MediaPublishError: LocalizedError, Equatable, Sendable {
    case notConnected
    case screenShareNotAllowed
    case videoNotAllowed
    case sfuPermissionDenied(source: MediaPublishSource)
    case trackNotFound(trackID: String)
    case unsupportedPlatform(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a voice channel."
        case .screenShareNotAllowed:
            return "Screen sharing is disabled for this audio-only channel."
        case .videoNotAllowed:
            return "Camera video publishing is disabled for this audio-only channel."
        case let .sfuPermissionDenied(source):
            return "SFU token permissions do not allow publishing \(source.rawValue)."
        case let .trackNotFound(trackID):
            return "Remote video track not found: \(trackID)."
        case let .unsupportedPlatform(reason):
            return "Screen sharing is unavailable on this platform: \(reason)."
        }
    }
}

/// Cross-platform microphone authorization state mirrored without importing AVFoundation in `MumboCore`.
public enum MicrophonePermissionStatus: String, Equatable, Sendable {
    case authorized
    case notDetermined = "not_determined"
    case denied
    case restricted
}

/// Actionable errors thrown when microphone authorization prevents capturing or publishing audio.
public enum MicrophonePermissionError: LocalizedError, Equatable, Sendable {
    case denied
    case restricted

    public var errorDescription: String? {
        #if os(macOS)
        let settingsPath = "System Settings > Privacy & Security > Microphone"
        #else
        let settingsPath = "Settings > Privacy & Security > Microphone"
        #endif
        switch self {
        case .denied:
            return "Microphone access is denied. Enable microphone access for Mumbo in \(settingsPath) to transmit audio."
        case .restricted:
            return "Microphone access is restricted on this device. Check Screen Time or device management policies in \(settingsPath)."
        }
    }

    public static func error(for status: MicrophonePermissionStatus) -> MicrophonePermissionError? {
        switch status {
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .authorized, .notDetermined:
            return nil
        }
    }
}

/// Snapshot of the 5s bidirectional audio callback watchdog state exposed to MCP diagnostics.
public struct MumboAudioWatchdogSnapshot: Equatable, Sendable {
    public let isActive: Bool
    public let isMonitoring: Bool
    public let stallThresholdMs: UInt64
    public let stalledDirections: [MumboAudioDirection]
    public let backoffAttempt: Int
    public let nextRecoveryAllowedInMs: UInt64
    public let alertEmitted: Bool
    public let inputMsSinceLastCallback: UInt64?
    public let outputMsSinceLastCallback: UInt64?

    public static let idle = MumboAudioWatchdogSnapshot()

    public init(
        isActive: Bool = false,
        isMonitoring: Bool = false,
        stallThresholdMs: UInt64 = 5_000,
        stalledDirections: [MumboAudioDirection] = [],
        backoffAttempt: Int = 0,
        nextRecoveryAllowedInMs: UInt64 = 0,
        alertEmitted: Bool = false,
        inputMsSinceLastCallback: UInt64? = nil,
        outputMsSinceLastCallback: UInt64? = nil
    ) {
        self.isActive = isActive
        self.isMonitoring = isMonitoring
        self.stallThresholdMs = stallThresholdMs > 0 ? stallThresholdMs : 5_000
        self.stalledDirections = Array(Set(stalledDirections)).sorted { $0.rawValue < $1.rawValue }
        self.backoffAttempt = max(0, backoffAttempt)
        self.nextRecoveryAllowedInMs = nextRecoveryAllowedInMs
        self.alertEmitted = alertEmitted
        self.inputMsSinceLastCallback = inputMsSinceLastCallback
        self.outputMsSinceLastCallback = outputMsSinceLastCallback
    }
}

/// Strictly redacted audio health snapshot combining the 5s callback watchdog state
/// and bidirectional 32-bucket P95/P99 callback latency histograms.
public struct MumboAudioHealthSnapshot: Equatable, Sendable {
    public let watchdog: MumboAudioWatchdogSnapshot
    public let inputLatency: MumboAudioLatencyHistogramSnapshot
    public let outputLatency: MumboAudioLatencyHistogramSnapshot
    public let updatedAt: String

    public init(
        watchdog: MumboAudioWatchdogSnapshot = .idle,
        inputLatency: MumboAudioLatencyHistogramSnapshot = .empty,
        outputLatency: MumboAudioLatencyHistogramSnapshot = .empty,
        updatedAt: String = MediaQoSSnapshot.iso8601Now()
    ) {
        self.watchdog = watchdog
        self.inputLatency = inputLatency
        self.outputLatency = outputLatency
        self.updatedAt = updatedAt
    }
}

/// Abstraction boundary between Mumbo's SwiftUI client and the underlying voice transport.
/// `LiveKitVoiceTransport` (in `MumboLiveKit`) conforms to this protocol using `livekit/client-sdk-swift`,
/// while unit tests and SwiftUI previews use `MockVoiceTransport` offline.
/// Privacy-safe monotonic per-phase timing breakdown for a cold connect or warm channel switch.
/// Intentionally contains zero tokens, JWTs, secrets, participant identities, passwords, or URLs.
public struct MumboJoinTimingSnapshot: Codable, Equatable, Sendable {
    public let mode: String
    public let alwaysPreparedAction: String
    public let serverConnectMs: Double
    public let tokenMintMs: Double
    public let micPermissionMs: Double
    public let audioPrepareMs: Double
    public let roomConnectMs: Double
    public let audioSubscribeMs: Double
    public let micPublishMs: Double
    public let timeToEnterMs: Double
    public let totalReadyMs: Double
    public let serverTimingACLMs: Double?
    public let serverTimingConflictMs: Double?
    public let serverTimingMintMs: Double?
    public let reusedCaptureOptions: Bool
    public let skippedRackAttach: Bool
    public let skippedNCAttach: Bool

    public init(
        mode: String,
        alwaysPreparedAction: String,
        serverConnectMs: Double = 0,
        tokenMintMs: Double = 0,
        micPermissionMs: Double = 0,
        audioPrepareMs: Double = 0,
        roomConnectMs: Double = 0,
        audioSubscribeMs: Double = 0,
        micPublishMs: Double = 0,
        timeToEnterMs: Double = 0,
        totalReadyMs: Double = 0,
        serverTimingACLMs: Double? = nil,
        serverTimingConflictMs: Double? = nil,
        serverTimingMintMs: Double? = nil,
        reusedCaptureOptions: Bool = false,
        skippedRackAttach: Bool = false,
        skippedNCAttach: Bool = false
    ) {
        self.mode = mode
        self.alwaysPreparedAction = alwaysPreparedAction
        self.serverConnectMs = Self.sanitizeNonNegative(serverConnectMs)
        self.tokenMintMs = Self.sanitizeNonNegative(tokenMintMs)
        self.micPermissionMs = Self.sanitizeNonNegative(micPermissionMs)
        self.audioPrepareMs = Self.sanitizeNonNegative(audioPrepareMs)
        self.roomConnectMs = Self.sanitizeNonNegative(roomConnectMs)
        self.audioSubscribeMs = Self.sanitizeNonNegative(audioSubscribeMs)
        self.micPublishMs = Self.sanitizeNonNegative(micPublishMs)
        self.timeToEnterMs = Self.sanitizeNonNegative(timeToEnterMs)
        self.totalReadyMs = Self.sanitizeNonNegative(totalReadyMs)
        self.serverTimingACLMs = serverTimingACLMs.map(Self.sanitizeNonNegative)
        self.serverTimingConflictMs = serverTimingConflictMs.map(Self.sanitizeNonNegative)
        self.serverTimingMintMs = serverTimingMintMs.map(Self.sanitizeNonNegative)
        self.reusedCaptureOptions = reusedCaptureOptions
        self.skippedRackAttach = skippedRackAttach
        self.skippedNCAttach = skippedNCAttach
    }

    public func redactedSummary() -> String {
        var parts = [
            "mumbo.audio.switch",
            "mode=\(mode)",
            "alwaysPrepared=\(alwaysPreparedAction)",
            String(format: "serverConnectMs=%.2f", serverConnectMs),
            String(format: "tokenMintMs=%.2f", tokenMintMs),
            String(format: "micPermissionMs=%.2f", micPermissionMs),
            String(format: "audioPrepareMs=%.2f", audioPrepareMs),
            String(format: "roomConnectMs=%.2f", roomConnectMs),
            String(format: "audioSubscribeMs=%.2f", audioSubscribeMs),
            String(format: "micPublishMs=%.2f", micPublishMs),
            String(format: "timeToEnterMs=%.2f", timeToEnterMs),
            String(format: "totalReadyMs=%.2f", totalReadyMs)
        ]
        if let serverTimingACLMs {
            parts.append(String(format: "serverTimingAclMs=%.2f", serverTimingACLMs))
        }
        if let serverTimingConflictMs {
            parts.append(String(format: "serverTimingConflictMs=%.2f", serverTimingConflictMs))
        }
        if let serverTimingMintMs {
            parts.append(String(format: "serverTimingMintMs=%.2f", serverTimingMintMs))
        }
        parts.append("reusedCaptureOptions=\(reusedCaptureOptions ? "true" : "false")")
        parts.append("skippedRackAttach=\(skippedRackAttach ? "true" : "false")")
        parts.append("skippedNCAttach=\(skippedNCAttach ? "true" : "false")")
        return parts.joined(separator: " ")
    }

    public func jsonValue() -> JSONValue {
        var serverTimingFields: [String: JSONValue] = [:]
        serverTimingFields["acl_ms"] = serverTimingACLMs.map { .double($0) } ?? .null
        serverTimingFields["conflict_ms"] = serverTimingConflictMs.map { .double($0) } ?? .null
        serverTimingFields["mint_ms"] = serverTimingMintMs.map { .double($0) } ?? .null
        return .object([
            "mode": .string(mode),
            "always_prepared_action": .string(alwaysPreparedAction),
            "server_connect_ms": .double(serverConnectMs),
            "token_mint_ms": .double(tokenMintMs),
            "mic_permission_ms": .double(micPermissionMs),
            "audio_prepare_ms": .double(audioPrepareMs),
            "room_connect_ms": .double(roomConnectMs),
            "audio_subscribe_ms": .double(audioSubscribeMs),
            "mic_publish_ms": .double(micPublishMs),
            "time_to_enter_ms": .double(timeToEnterMs),
            "total_ready_ms": .double(totalReadyMs),
            "server_timing": .object(serverTimingFields),
            "reused_capture_options": .bool(reusedCaptureOptions),
            "skipped_rack_attach": .bool(skippedRackAttach),
            "skipped_nc_attach": .bool(skippedNCAttach)
        ])
    }

    private static func sanitizeNonNegative(_ value: Double) -> Double {
        value.isFinite && value >= 0.0 ? value : 0.0
    }
}

@MainActor
public protocol VoiceTransport: AnyObject {
    var connectionState: VoiceConnectionState { get }
    var mediaPlaneState: MediaPlaneState { get }
    var lastDisconnectReason: MumboDisconnectReason? { get }
    var isMuted: Bool { get }
    var isDeafened: Bool { get }
    var isServerMuted: Bool { get }
    var isServerDeafened: Bool { get }
    var localAudioLevel: Float { get }
    var localInputMonitorLevel: Float { get }
    var localInputMonitorDBFS: Float { get }
    var isLocalInputCaptureActive: Bool { get }
    var participants: [MumboParticipant] { get }
    var inputDevices: [MumboAudioDevice] { get }
    var outputDevices: [MumboAudioDevice] { get }
    var selectedInputDeviceID: String? { get }
    var selectedOutputDeviceID: String? { get }
    var inputChannelMapping: MumboInputChannelMapping { get }
    var rackMeterSnapshot: MumboAudioRackMeterSnapshot { get }
    var audioProcessingConfig: AudioProcessingConfig { get }
    var audioProcessingBackendStatus: AudioProcessingBackendStatus? { get }
    var connectionOptions: VoiceConnectionOptions { get set }
    var videoPublishDefaults: VideoPublishDefaults { get set }
    var channelMediaACL: ChannelMediaACL { get }
    var isScreenShareEnabled: Bool { get }
    var isCameraEnabled: Bool { get }
    var isRecording: Bool { get }
    var screenShareCaptureBackend: ScreenShareCaptureBackend? { get }
    var remoteVideoTracks: [RemoteVideoTrackInfo] { get }
    var currentMediaQoS: MediaQoSSnapshot? { get }
    var currentAudioHealth: MumboAudioHealthSnapshot? { get }
    var loopbackMode: MumboLoopbackMode { get }
    var loopbackGain: Double { get }
    var isLoopbackActive: Bool { get }
    var loopbackAudioLevel: Float { get }
    var loopbackTelemetry: MumboLoopbackTelemetry? { get }
    var onLoopbackTelemetryUpdate: ((MumboLoopbackTelemetry?) -> Void)? { get set }
    var e2eeState: MumboE2EEState { get }
    var e2eeConfiguration: MumboE2EEConfiguration { get }
    var e2eeKeyIndex: Int32 { get }
    var e2eeEpoch: UInt64 { get }
    var e2eeEpochID: String? { get }
    var e2eeForwardSecrecyFingerprint: String? { get }
    var e2eePeerCount: Int { get }
    var e2eeLastRotationReason: E2EEKeyEnvelope.RotationReason? { get }
    var onStateChange: (() -> Void)? { get set }
    var onTelemetryChange: (() -> Void)? { get set }
    var onMediaStateChange: (() -> Void)? { get set }
    var onRecordingStateChange: ((Bool) -> Void)? { get set }
    var onAudioRouteFallback: ((String) -> Void)? { get set }
    var onAudioHealthWarning: ((String) -> Void)? { get set }
    var lastJoinTimingSnapshot: MumboJoinTimingSnapshot? { get }
    var onJoinTimingSnapshot: ((MumboJoinTimingSnapshot) -> Void)? { get set }
    var onSDKReconnecting: (() -> Void)? { get set }
    var onSDKReconnected: (() -> Void)? { get set }
    var onDisconnectedWithReason: ((MumboDisconnectReason) -> Void)? { get set }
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
    func switchChannel(
        using joinToken: JoinTokenResponse,
        preserveAudioSession: Bool,
        preserveParticipantAudioSettings: Bool
    ) async throws
    func prepareAudioIntent(muted: Bool, deafened: Bool)
    func prewarmConnection(url: String)
    func setJoinContextTiming(
        serverConnectMs: Double?,
        tokenMintMs: Double?,
        serverTiming: MumboTokenServerTiming?
    )
    func disconnect() async
    func configureE2EE(_ configuration: MumboE2EEConfiguration, initialKey: MumboE2EEKeyMaterial?) async throws
    func rotateE2EEKey(keyData: Data, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent
    func ratchetE2EEKey(participantIdentity: String?, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent
    func recoverE2EEKeyMismatch() async throws -> MumboE2EEKeyRotationEvent
    func clearE2EEKeys() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
    func setPushToTalkActive(_ active: Bool) async
    func setTransmitMode(_ mode: MumboTransmitMode)
    func setVADConfiguration(_ configuration: MumboVADConfiguration)
    func setInputMicGain(_ gain: Float)
    func setPostVADAGCEnabled(_ enabled: Bool)
    func setInputChannelMapping(_ mapping: MumboInputChannelMapping)
    var isCustomRendererEnabled: Bool { get }
    func setChannelMediaACL(_ acl: ChannelMediaACL)
    func setScreenShareEnabled(_ enabled: Bool, includeAppAudio: Bool) async throws
    func setScreenShareEnabled(_ enabled: Bool, config: ScreenShareCaptureOptionsConfig) async throws
    func setCameraEnabled(_ enabled: Bool) async throws
    func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async throws
    func setRemoteStreamAudioVolume(trackID: String, volume: Double) async
    func setRemoteStreamAudioMuted(trackID: String, muted: Bool) async
    func videoQoSSnapshot(for trackID: String) -> VideoQoSSnapshot?
    func hasRenderableVideoTrack(trackID: String) -> Bool
    func selectInputDevice(id: String) async throws
    func selectOutputDevice(id: String) async throws
    func refreshAudioDevices()
    func setParticipantVolume(id: String, volume: Double) async
    func setParticipantLocalMuted(id: String, muted: Bool) async
    var downlinkAudioStatus: MumboAudioMixStatus { get }
    var onDownlinkAudioMixEvent: ((MumboDownlinkAudioTransportEvent) -> Void)? { get set }
    func setDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting)
    func muteAndUnsubscribeRawAudioTrack(for identity: String, completion: @escaping @MainActor () -> Void)
    func setPrioritySpeakerDuckingConfig(_ config: PrioritySpeakerDuckingConfig)
    func setPrioritySpeakerOverrides(_ participantIDs: Set<String>)
    func setGlobalOutputVolume(_ volume: Double)
    func setSpeakerOutputPreferred(_ preferred: Bool)
    func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws
    func setAudioQualityPreferences(_ preferences: UserAudioQualityPreferences)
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
    var splitStreamState: SplitStreamRoomState { get }
    var isStreamSplitActive: Bool { get }
    var activeVoiceServerURL: String? { get }
    var activeStreamServerURL: String? { get }
    func connectSplitStreamRoom(using liveToken: LiveStreamTokenResponse) async throws
    func disconnectSplitStreamRoom() async
    func startLocalLoopback(gain: Double, deafened: Bool) async throws
    func startServerLoopback(session: LoopbackSessionResponse, gain: Double, deafened: Bool) async throws
    func stopLoopback() async
    func setLoopbackGain(_ gain: Double)
    func setLoopbackOutputMuted(_ muted: Bool)
    func setChannelUplinkPaused(_ paused: Bool) async
    func fetchLoopbackTelemetry() async -> MumboLoopbackTelemetry?
}

public extension VoiceTransport {
    var loopbackMode: MumboLoopbackMode { .off }
    var loopbackGain: Double { MumboLoopbackDefaults.defaultGain }
    var isLoopbackActive: Bool { false }
    var loopbackAudioLevel: Float { 0.0 }
    var loopbackTelemetry: MumboLoopbackTelemetry? { nil }
    var onLoopbackTelemetryUpdate: ((MumboLoopbackTelemetry?) -> Void)? {
        get { nil }
        set {}
    }
    var onTelemetryChange: (() -> Void)? {
        get { nil }
        set {}
    }

    func startLocalLoopback(gain: Double, deafened: Bool) async throws {}
    func startServerLoopback(session: LoopbackSessionResponse, gain: Double, deafened: Bool) async throws {}
    func stopLoopback() async {}
    var splitStreamState: SplitStreamRoomState { .disconnected }
    var isStreamSplitActive: Bool { false }
    var activeVoiceServerURL: String? { nil }
    var activeStreamServerURL: String? { nil }
    func connectSplitStreamRoom(using liveToken: LiveStreamTokenResponse) async throws {}
    func disconnectSplitStreamRoom() async {}
    func setLoopbackGain(_ gain: Double) {}
    func setLoopbackOutputMuted(_ muted: Bool) {}
    func setChannelUplinkPaused(_ paused: Bool) async {}
    func fetchLoopbackTelemetry() async -> MumboLoopbackTelemetry? { loopbackTelemetry }

    var isServerMuted: Bool { false }
    var isServerDeafened: Bool { false }
    var audioProcessingBackendStatus: AudioProcessingBackendStatus? { nil }
    var localInputMonitorLevel: Float { localAudioLevel }
    var localInputMonitorDBFS: Float { MumboAudioDSPHelpers.normalizedToDBFS(localInputMonitorLevel) }
    var isLocalInputCaptureActive: Bool { !isMuted && !isDeafened && !isServerMuted && !isServerDeafened }

    func setPushToTalkActive(_ active: Bool) async {
        try? await setMuted(!active)
    }

    func setTransmitMode(_ mode: MumboTransmitMode) {}

    func setVADConfiguration(_ configuration: MumboVADConfiguration) {}

    func setInputMicGain(_ gain: Float) {}

    func setPostVADAGCEnabled(_ enabled: Bool) {}

    func setInputChannelMapping(_ mapping: MumboInputChannelMapping) {}

    func refreshAudioDevices() {}

    var isCustomRendererEnabled: Bool { MumboCustomAudioIOGate.defaultCustomRendererEnabled }

    func setPrioritySpeakerDuckingConfig(_ config: PrioritySpeakerDuckingConfig) {}

    var downlinkAudioStatus: MumboAudioMixStatus { .defaultDirect }

    var onDownlinkAudioMixEvent: ((MumboDownlinkAudioTransportEvent) -> Void)? {
        get { nil }
        set {}
    }

    func setDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting) {}

    func muteAndUnsubscribeRawAudioTrack(for identity: String, completion: @escaping @MainActor () -> Void) {
        completion()
    }

    func setPrioritySpeakerOverrides(_ participantIDs: Set<String>) {}

    func setAudioQualityPreferences(_ preferences: UserAudioQualityPreferences) {}

    var isRecording: Bool { false }

    var onRecordingStateChange: ((Bool) -> Void)? {
        get { nil }
        set {}
    }

    var onAudioRouteFallback: ((String) -> Void)? {
        get { nil }
        set {}
    }

    var onAudioHealthWarning: ((String) -> Void)? {
        get { nil }
        set {}
    }

    var lastJoinTimingSnapshot: MumboJoinTimingSnapshot? { nil }

    var onJoinTimingSnapshot: ((MumboJoinTimingSnapshot) -> Void)? {
        get { nil }
        set {}
    }

    func prewarmConnection(url: String) {}

    func setJoinContextTiming(
        serverConnectMs: Double?,
        tokenMintMs: Double?,
        serverTiming: MumboTokenServerTiming?
    ) {}

    func setGlobalOutputVolume(_ volume: Double) {}

    func setSpeakerOutputPreferred(_ preferred: Bool) {}

    func fetchMediaQoS() async -> MediaQoSSnapshot? {
        currentMediaQoS
    }

    var currentAudioHealth: MumboAudioHealthSnapshot? {
        nil
    }

    var e2eeEpochID: String? { nil }
    var e2eeForwardSecrecyFingerprint: String? { nil }
    var e2eePeerCount: Int { 0 }
    var e2eeLastRotationReason: E2EEKeyEnvelope.RotationReason? { nil }

    func rotateE2EEKey(keyData: Data) async throws -> MumboE2EEKeyRotationEvent {
        try await rotateE2EEKey(keyData: keyData, keyIndex: nil)
    }

    func ratchetE2EEKey() async throws -> MumboE2EEKeyRotationEvent {
        try await ratchetE2EEKey(participantIdentity: nil, keyIndex: nil)
    }

    func recoverE2EEKeyMismatch() async throws -> MumboE2EEKeyRotationEvent {
        try await ratchetE2EEKey(participantIdentity: nil, keyIndex: nil)
    }

    func setScreenShareEnabled(_ enabled: Bool) async throws {
        try await setScreenShareEnabled(enabled, includeAppAudio: videoPublishDefaults.screenShareIncludeAppAudio)
    }

    func setScreenShareEnabled(_ enabled: Bool, config: ScreenShareCaptureOptionsConfig) async throws {
        var updated = videoPublishDefaults
        updated.screenShareFPS = config.preset.targetFPS
        updated.screenShareMaxBitrateBps = config.preset.maxBitrateBps
        updated.screenShareIncludeAppAudio = config.includeSystemAudio
        videoPublishDefaults = updated
        try await setScreenShareEnabled(enabled, includeAppAudio: config.includeSystemAudio)
    }

    func setRemoteStreamAudioVolume(trackID: String, volume: Double) async {}

    func setRemoteStreamAudioMuted(trackID: String, muted: Bool) async {}

    func videoQoSSnapshot(for trackID: String) -> VideoQoSSnapshot? { nil }

    func hasRenderableVideoTrack(trackID: String) -> Bool { false }

    func connect(using joinToken: JoinTokenResponse, mediaACL: ChannelMediaACL) async throws {
        try await connect(using: joinToken)
        setChannelMediaACL(mediaACL)
    }

    func switchChannel(
        using joinToken: JoinTokenResponse,
        preserveAudioSession: Bool,
        preserveParticipantAudioSettings: Bool
    ) async throws {
        try await connect(using: joinToken)
    }

    func prepareAudioIntent(muted: Bool, deafened: Bool) {}
}

/// In-memory `VoiceTransport` implementation for offline tests and previews.
@MainActor
public final class MockVoiceTransport: VoiceTransport {
    public private(set) var connectionState: VoiceConnectionState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var mediaPlaneState: MediaPlaneState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var lastDisconnectReason: MumboDisconnectReason?
    public private(set) var isMuted: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isDeafened: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isServerMuted: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isServerDeafened: Bool = false {
        didSet { onStateChange?() }
    }
    public var localAudioLevel: Float = 0.0 {
        didSet { onTelemetryChange?() }
    }
    public var localInputMonitorLevel: Float = 0.0 {
        didSet { onTelemetryChange?() }
    }
    public var isLocalInputCaptureActive: Bool = true {
        didSet { onStateChange?() }
    }
    public var participants: [MumboParticipant] = [] {
        didSet {
            if MumboAudioTelemetryStore.structuralParticipantsEqual(oldValue, participants) {
                onTelemetryChange?()
            } else {
                onStateChange?()
            }
        }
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
    public var audioProcessingBackendStatus: AudioProcessingBackendStatus? {
        didSet { onStateChange?() }
    }
    private var baseChannelAudioProcessingConfig: AudioProcessingConfig = .preset(.voice)
    private var activePolicyCeilingBps: Int?
    public private(set) var lastAudioQualityPreferences: UserAudioQualityPreferences?
    public private(set) var noiseCancellationProvider: (any NoiseCancellationProvider)?
    public private(set) var appliedAudioProcessingConfigs: [AudioProcessingConfig] = []
    public private(set) var microphoneCaptureActivatedCount: Int = 0
    public var connectionOptions: VoiceConnectionOptions = .default
    public var videoPublishDefaults: VideoPublishDefaults = .default
    public private(set) var configuredChannelMediaACL: ChannelMediaACL = .audioOnly
    public private(set) var simulatedSFUMediaACL: ChannelMediaACL?
    public var channelMediaACL: ChannelMediaACL {
        if let simulatedSFUMediaACL {
            return configuredChannelMediaACL.intersecting(with: simulatedSFUMediaACL)
        }
        return configuredChannelMediaACL
    }
    public private(set) var isScreenShareEnabled: Bool = false
    public private(set) var isCameraEnabled: Bool = false
    public private(set) var isRecording: Bool = false
    public private(set) var splitStreamState: SplitStreamRoomState = .disconnected {
        didSet { onMediaStateChange?() }
    }
    public private(set) var activeVoiceServerURL: String?
    public private(set) var activeStreamServerURL: String?
    public var isStreamSplitActive: Bool {
        splitStreamState.status != .disconnected
    }
    public private(set) var splitStreamConnectCallCount: Int = 0
    public private(set) var splitStreamDisconnectCallCount: Int = 0
    public private(set) var lastSplitStreamToken: LiveStreamTokenResponse?
    public var nextSplitStreamConnectError: Error?
    public var simulatedSplitStreamConnectDelayNs: UInt64 = 0
    private var splitStreamGeneration: UInt64 = 0
    public private(set) var loopbackMode: MumboLoopbackMode = .off {
        didSet { onStateChange?() }
    }
    public private(set) var loopbackGain: Double = MumboLoopbackDefaults.defaultGain
    public private(set) var isLoopbackActive: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isLoopbackOutputMuted: Bool = false
    public private(set) var isChannelUplinkPaused: Bool = false
    public var loopbackAudioLevel: Float = 0.0 {
        didSet { onTelemetryChange?() }
    }
    public private(set) var loopbackTelemetry: MumboLoopbackTelemetry? {
        didSet {
            onLoopbackTelemetryUpdate?(loopbackTelemetry)
            onTelemetryChange?()
        }
    }
    public var onLoopbackTelemetryUpdate: ((MumboLoopbackTelemetry?) -> Void)?
    public var mockLoopbackTelemetry: MumboLoopbackTelemetry?
    public var nextLoopbackError: Error?
    public private(set) var startLocalLoopbackCallCount: Int = 0
    public private(set) var startServerLoopbackCallCount: Int = 0
    public private(set) var stopLoopbackCallCount: Int = 0
    public private(set) var lastLoopbackSessionID: String?
    public private(set) var lastLoopbackAudioProfile: ChannelAudioProfile?
    public private(set) var screenShareCaptureBackend: ScreenShareCaptureBackend?
    public private(set) var remoteVideoTracks: [RemoteVideoTrackInfo] = []
    public private(set) var screenShareActivationCount: Int = 0
    public private(set) var cameraActivationCount: Int = 0
    public private(set) var lastScreenShareIncludeAppAudio: Bool = false
    public private(set) var lastScreenShareConfig: ScreenShareCaptureOptionsConfig?
    public private(set) var remoteStreamAudioVolumes: [String: Double] = [:]
    public private(set) var remoteStreamAudioMutedIDs: Set<String> = []
    public var mockVideoQoSSnapshots: [String: VideoQoSSnapshot] = [:]
    public var mockRenderableVideoTrackIDs: Set<String> = []
    public var mockConnectionStats: MumboConnectionStats?
    public var mockMediaQoS: MediaQoSSnapshot?
    public var mockAudioHealth: MumboAudioHealthSnapshot?
    public var currentAudioHealth: MumboAudioHealthSnapshot? {
        guard case .connected = connectionState else { return nil }
        return mockAudioHealth
    }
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
    public var onTelemetryChange: (() -> Void)?
    public var onMediaStateChange: (() -> Void)?
    public var onRecordingStateChange: ((Bool) -> Void)?
    public var onAudioRouteFallback: ((String) -> Void)?
    public var onAudioHealthWarning: ((String) -> Void)?
    public var lastJoinTimingSnapshot: MumboJoinTimingSnapshot?
    public var onJoinTimingSnapshot: ((MumboJoinTimingSnapshot) -> Void)?
    public private(set) var prewarmedURLs: [String] = []
    public private(set) var lastServerConnectMs: Double?
    public private(set) var lastTokenMintMs: Double?
    public private(set) var lastTokenServerTiming: MumboTokenServerTiming?
    public var onSDKReconnecting: (() -> Void)?
    public var onSDKReconnected: (() -> Void)?
    public var onDisconnectedWithReason: ((MumboDisconnectReason) -> Void)?
    public var onChatMessageReceived: ((MumboChatMessage) -> Void)?
    public var onChannelSwitchRequested: ((ChannelSwitchCommand) -> Void)?
    public var onTextStreamReceived: ((MumboTextMessage) -> Void)?
    public var onByteStreamReceived: ((MumboByteStreamMessage) -> Void)?
    public var onTelemetryFrameReceived: ((MumboTelemetryFrame) -> Void)?
    public var onE2EEStateChange: ((MumboE2EEState) -> Void)?
    public var onE2EEKeyRotation: ((MumboE2EEKeyRotationEvent) -> Void)?
    public var onE2EEDecryptionFailure: ((MumboE2EEDecryptionFailureEvent) -> Void)?
    public var onDownlinkAudioMixEvent: ((MumboDownlinkAudioTransportEvent) -> Void)?
    public private(set) var downlinkAudioRouting: MumboDownlinkAudioRouting = .defaultDirect
    public private(set) var recordedDownlinkAudioRoutings: [MumboDownlinkAudioRouting] = []
    public private(set) var recordedMuteAndUnsubscribeIdentities: [String] = []
    public var deferMuteAndUnsubscribeCompletion: Bool = false
    private var pendingMuteAndUnsubscribeCompletions: [String: [@MainActor () -> Void]] = [:]
    public var downlinkAudioStatus: MumboAudioMixStatus {
        downlinkAudioRouting.status
    }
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
    public private(set) var e2eeEpochID: String?
    public private(set) var e2eeForwardSecrecyFingerprint: String?
    public private(set) var e2eePeerCount: Int = 0
    public private(set) var e2eeLastRotationReason: E2EEKeyEnvelope.RotationReason?
    public private(set) var e2eeRotationEvents: [MumboE2EEKeyRotationEvent] = []
    public private(set) var e2eeDecryptionFailures: [MumboE2EEDecryptionFailureEvent] = []
    public private(set) var e2eeDispatchedEnvelopes: [E2EEKeyEnvelope] = []
    private var activeE2EEKeyMaterial: MumboE2EEKeyMaterial?
    private var hasStagedE2EEKey: Bool = false
    public let e2eeEpochController = MumboE2EEEpochController()

    public var hasRetainedE2EEKeyMaterial: Bool {
        guard let material = activeE2EEKeyMaterial else { return false }
        return !material.isZeroized
    }

    public private(set) var lastJoinToken: JoinTokenResponse?
    public private(set) var connectCallCount: Int = 0
    public private(set) var switchChannelCallCount: Int = 0
    public private(set) var disconnectCallCount: Int = 0
    public private(set) var setMutedCallCount: Int = 0
    public private(set) var setDeafenedCallCount: Int = 0
    public private(set) var lastPreserveAudioSession: Bool?
    public private(set) var lastPreserveParticipantAudioSettings: Bool?
    public private(set) var switchChannelHistory: [(roomName: String, preserveAudioSession: Bool, preserveParticipantAudioSettings: Bool)] = []
    public private(set) var connectionGeneration: UInt64 = 0
    public var simulatedConnectDelayNs: UInt64 = 0
    public var perRoomConnectDelayNs: [String: UInt64] = [:]
    public var nextSwitchError: Error?
    public var onConnectStarted: ((String) -> Void)?
    public private(set) var lastSwitchAck: ChannelSwitchAck?
    public private(set) var switchValidator = ChannelSwitchValidator()
    public private(set) var participantVolumes: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDs: Set<String> = []
    public private(set) var participantVolumesAtLastConnect: [String: Double] = [:]
    public private(set) var locallyMutedParticipantIDsAtLastConnect: Set<String> = []
    public private(set) var prioritySpeakerDuckingConfig: PrioritySpeakerDuckingConfig = .default
    public private(set) var prioritySpeakerOverrides: Set<String> = []
    public private(set) var globalOutputVolume: Double = MumboPreferencesStore.globalOutputVolumeDefault
    public private(set) var isSpeakerOutputPreferred: Bool = true
    public private(set) var lastTransmitMode: MumboTransmitMode = .vad
    public private(set) var lastVADConfiguration: MumboVADConfiguration = .default
    public private(set) var lastInputMicGain: Float = 1.0
    public private(set) var lastPostVADAGCEnabled: Bool?
    public private(set) var inputChannelMapping: MumboInputChannelMapping = .default
    public private(set) var sentChatMessages: [String] = []
    public private(set) var sentTextStreams: [MumboTextMessage] = []
    public private(set) var sentByteStreams: [MumboByteStreamMessage] = []
    public private(set) var publishedTelemetryFrames: [MumboTelemetryFrame] = []
    public private(set) var registeredRPCMethods: [String: MumboRPCHandler] = [:]
    public var mockRPCHandler: ((String, String, String, TimeInterval) async throws -> String)?
    public var mockRPCError: Error?
    public var nextConnectError: Error?
    public var mockSetMutedError: Error?
    public var mockSetDeafenedError: Error?
    public var mockSetScreenShareError: Error?
    public var mockSetCameraError: Error?
    public var mockSendTextStreamError: Error?
    public var mockSendByteStreamError: Error?

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func prepareAudioIntent(muted: Bool, deafened: Bool) {
        let effectiveDeafened = isServerDeafened ? true : deafened
        let effectiveMuted = (effectiveDeafened || isServerMuted) ? true : muted
        isDeafened = effectiveDeafened
        isMuted = effectiveMuted
        if effectiveMuted || effectiveDeafened {
            localAudioLevel = 0.0
        }
        setLoopbackOutputMuted(effectiveDeafened)
    }

    public func prewarmConnection(url: String) {
        prewarmedURLs.append(url)
    }

    public func setJoinContextTiming(
        serverConnectMs: Double?,
        tokenMintMs: Double?,
        serverTiming: MumboTokenServerTiming?
    ) {
        lastServerConnectMs = serverConnectMs
        lastTokenMintMs = tokenMintMs
        lastTokenServerTiming = serverTiming
    }

    public func switchChannel(
        using joinToken: JoinTokenResponse,
        preserveAudioSession: Bool,
        preserveParticipantAudioSettings: Bool
    ) async throws {
        switchChannelCallCount += 1
        lastPreserveAudioSession = preserveAudioSession
        lastPreserveParticipantAudioSettings = preserveParticipantAudioSettings
        switchChannelHistory.append((
            roomName: joinToken.roomName,
            preserveAudioSession: preserveAudioSession,
            preserveParticipantAudioSettings: preserveParticipantAudioSettings
        ))
        if let error = nextSwitchError {
            nextSwitchError = nil
            throw error
        }
        if !preserveParticipantAudioSettings {
            participantVolumes.removeAll()
            locallyMutedParticipantIDs.removeAll()
        }
        try await connect(using: joinToken)
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        if let error = nextConnectError {
            nextConnectError = nil
            throw error
        }
        connectionGeneration &+= 1
        let expectedGeneration = connectionGeneration
        connectCallCount += 1
        onConnectStarted?(joinToken.roomName)
        let delayNs = perRoomConnectDelayNs[joinToken.roomName] ?? simulatedConnectDelayNs
        if delayNs > 0 {
            try await Task.sleep(nanoseconds: delayNs)
            try Task.checkCancellation()
            guard expectedGeneration == connectionGeneration else {
                return
            }
        }
        microphoneCaptureActivatedCount += 1
        configuredChannelMediaACL = .audioOnly
        simulatedSFUMediaACL = nil
        isScreenShareEnabled = false
        isCameraEnabled = false
        screenShareCaptureBackend = nil
        lastScreenShareIncludeAppAudio = false
        remoteVideoTracks.removeAll()
        let baseConfig = audioProcessingConfig.resolved(for: joinToken)
        baseChannelAudioProcessingConfig = baseConfig
        activePolicyCeilingBps = joinToken.resolvedAudioPreset?.policyMaxBitrateBps
            ?? baseConfig.profile.policyMaxBitrateBps
        let resolvedConfig = audioProcessingConfig.resolved(
            for: joinToken,
            userPreferences: lastAudioQualityPreferences
        )
        audioProcessingConfig = resolvedConfig
        appliedAudioProcessingConfigs.append(resolvedConfig)
        participantVolumesAtLastConnect = participantVolumes
        locallyMutedParticipantIDsAtLastConnect = locallyMutedParticipantIDs
        let wasConnected: Bool
        if case .connected = connectionState {
            wasConnected = true
        } else {
            wasConnected = false
        }
        connectionState = .connecting(roomName: joinToken.roomName)
        mediaPlaneState = .connecting
        lastDisconnectReason = nil
        lastJoinToken = joinToken
        activeVoiceServerURL = joinToken.url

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
        let stagedKeyForConnect = hasStagedE2EEKey
        hasStagedE2EEKey = false
        e2eeConfiguration = effectiveE2EE
        if effectiveE2EE.enabled {
            if wasConnected && !stagedKeyForConnect {
                // Direct room switch without staging a new key: never reuse the prior room's key.
                activeE2EEKeyMaterial?.zeroize()
                activeE2EEKeyMaterial = nil
            }
            e2eeEpochController.startSession(
                roomName: joinToken.roomName,
                localIdentity: joinToken.identity,
                configuration: effectiveE2EE,
                initialKey: activeE2EEKeyMaterial
            )
            if let key = activeE2EEKeyMaterial, !key.isZeroized {
                e2eeKeyIndex = key.keyIndex
                e2eeEpoch = key.epoch
                syncEpochMetadataFromController()
                e2eeState = .active
            } else {
                e2eeKeyIndex = 0
                e2eeEpoch = 0
                syncEpochMetadataFromController()
                e2eeState = .keyMismatch
            }
        } else {
            e2eeEpochController.reset()
            activeE2EEKeyMaterial?.zeroize()
            activeE2EEKeyMaterial = nil
            e2eeKeyIndex = 0
            e2eeEpoch = 0
            syncEpochMetadataFromController()
            e2eeState = .disabled
        }

        connectionState = .connected(roomName: joinToken.roomName)
        mediaPlaneState = .connected
        onMediaStateChange?()
    }

    public func disconnect() async {
        connectionGeneration &+= 1
        disconnectCallCount += 1
        lastJoinToken = nil
        activePolicyCeilingBps = nil
        baseChannelAudioProcessingConfig = .preset(.voice)
        localAudioLevel = 0.0
        localInputMonitorLevel = 0.0
        configuredChannelMediaACL = .audioOnly
        simulatedSFUMediaACL = nil
        isScreenShareEnabled = false
        isCameraEnabled = false
        isRecording = false
        screenShareCaptureBackend = nil
        lastScreenShareIncludeAppAudio = false
        remoteVideoTracks.removeAll()
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()
        await clearE2EEKeys()
        await stopLoopback()
        await disconnectSplitStreamRoom()
        activeVoiceServerURL = nil
        onRecordingStateChange?(false)
        lastDisconnectReason = .userInitiated
        mediaPlaneState = .disconnected
        connectionState = .disconnected
        onMediaStateChange?()
    }

    public func setDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting) {
        downlinkAudioRouting = routing
        recordedDownlinkAudioRoutings.append(routing)
        onStateChange?()
    }

    public func muteAndUnsubscribeRawAudioTrack(for identity: String, completion: @escaping @MainActor () -> Void) {
        recordedMuteAndUnsubscribeIdentities.append(identity)
        if deferMuteAndUnsubscribeCompletion {
            pendingMuteAndUnsubscribeCompletions[identity, default: []].append(completion)
        } else {
            completion()
        }
    }

    public func completeDeferredMuteAndUnsubscribe(for identity: String) {
        guard let callbacks = pendingMuteAndUnsubscribeCompletions.removeValue(forKey: identity) else {
            return
        }
        for callback in callbacks {
            callback()
        }
    }

    public func simulateDownlinkAudioMixEvent(_ event: MumboDownlinkAudioTransportEvent) {
        onDownlinkAudioMixEvent?(event)
    }

    public func connectSplitStreamRoom(using liveToken: LiveStreamTokenResponse) async throws {
        splitStreamGeneration &+= 1
        let expectedGen = splitStreamGeneration
        splitStreamConnectCallCount += 1
        lastSplitStreamToken = liveToken
        splitStreamState = SplitStreamRoomState(
            status: .connecting,
            streamNodeID: liveToken.streamNodeID,
            streamNodeRegion: liveToken.streamNodeRegion,
            liveRoomName: liveToken.roomName
        )
        if simulatedSplitStreamConnectDelayNs > 0 {
            try await Task.sleep(nanoseconds: simulatedSplitStreamConnectDelayNs)
            guard expectedGen == splitStreamGeneration else {
                return
            }
        }
        if let error = nextSplitStreamConnectError {
            nextSplitStreamConnectError = nil
            splitStreamState = SplitStreamRoomState(
                status: .failed,
                streamNodeID: liveToken.streamNodeID,
                streamNodeRegion: liveToken.streamNodeRegion,
                liveRoomName: liveToken.roomName,
                errorMessage: error.localizedDescription
            )
            throw error
        }
        guard expectedGen == splitStreamGeneration else {
            return
        }
        activeStreamServerURL = liveToken.url
        splitStreamState = SplitStreamRoomState(
            status: .connected,
            streamNodeID: liveToken.streamNodeID,
            streamNodeRegion: liveToken.streamNodeRegion,
            liveRoomName: liveToken.roomName
        )
    }

    public func disconnectSplitStreamRoom() async {
        splitStreamGeneration &+= 1
        splitStreamDisconnectCallCount += 1
        lastSplitStreamToken = nil
        activeStreamServerURL = nil
        if splitStreamState != .disconnected {
            splitStreamState = .disconnected
        }
    }

    /// Simulates a mid-session Node B disconnect emitting `.failed` through `onMediaStateChange`.
    public func simulateSplitStreamDisconnect(errorMessage: String?) {
        splitStreamGeneration &+= 1
        let priorNodeID = splitStreamState.streamNodeID
        let priorRegion = splitStreamState.streamNodeRegion
        let priorRoom = splitStreamState.liveRoomName
        activeStreamServerURL = nil
        splitStreamState = SplitStreamRoomState(
            status: .failed,
            streamNodeID: priorNodeID,
            streamNodeRegion: priorRegion,
            liveRoomName: priorRoom,
            errorMessage: errorMessage
        )
    }

    // MARK: - Audio Loopback Monitoring (Mock)

    public func startLocalLoopback(gain: Double, deafened: Bool) async throws {
        if let error = nextLoopbackError {
            nextLoopbackError = nil
            throw error
        }
        startLocalLoopbackCallCount += 1
        loopbackGain = MumboLoopbackDefaults.clampGain(gain)
        isLoopbackOutputMuted = deafened || isDeafened || isServerDeafened
        isChannelUplinkPaused = true
        lastLoopbackSessionID = nil
        lastLoopbackAudioProfile = nil
        loopbackTelemetry = nil
        loopbackMode = .local
        isLoopbackActive = true
        if isLoopbackOutputMuted {
            loopbackAudioLevel = 0.0
        }
    }

    public func startServerLoopback(
        session: LoopbackSessionResponse,
        gain: Double,
        deafened: Bool
    ) async throws {
        if let error = nextLoopbackError {
            nextLoopbackError = nil
            throw error
        }
        startServerLoopbackCallCount += 1
        loopbackGain = MumboLoopbackDefaults.clampGain(gain)
        isLoopbackOutputMuted = deafened || isDeafened || isServerDeafened
        isChannelUplinkPaused = true
        lastLoopbackSessionID = session.sessionID
        lastLoopbackAudioProfile = session.audioProfile
        loopbackMode = .server
        isLoopbackActive = true
        loopbackTelemetry = mockLoopbackTelemetry ?? MumboLoopbackTelemetry(
            rttMs: 14.0,
            jitterMs: 1.8,
            packetLossRatio: 0.0,
            audioCodec: "audio/opus",
            audioProfile: session.audioProfile,
            bitrateKbps: session.audioProfile == .musicHiFi ? 256.0 : (session.audioProfile == .lowBandwidth ? 24.0 : 64.0),
            connectionQuality: .excellent
        )
        if isLoopbackOutputMuted {
            loopbackAudioLevel = 0.0
        }
    }

    public func stopLoopback() async {
        stopLoopbackCallCount += 1
        loopbackMode = .off
        isLoopbackActive = false
        isLoopbackOutputMuted = isDeafened || isServerDeafened
        isChannelUplinkPaused = false
        lastLoopbackSessionID = nil
        lastLoopbackAudioProfile = nil
        loopbackAudioLevel = 0.0
        loopbackTelemetry = nil
    }

    public func setLoopbackGain(_ gain: Double) {
        let clamped = MumboLoopbackDefaults.clampGain(gain)
        guard abs(loopbackGain - clamped) > 0.000_001 else { return }
        loopbackGain = clamped
        onStateChange?()
    }

    public func setLoopbackOutputMuted(_ muted: Bool) {
        isLoopbackOutputMuted = muted
        if muted && loopbackAudioLevel != 0.0 {
            loopbackAudioLevel = 0.0
        }
    }

    public func setChannelUplinkPaused(_ paused: Bool) async {
        isChannelUplinkPaused = paused
        if paused && localAudioLevel != 0.0 {
            localAudioLevel = 0.0
        }
    }

    public func fetchLoopbackTelemetry() async -> MumboLoopbackTelemetry? {
        guard loopbackMode == .server, isLoopbackActive else {
            return nil
        }
        if let mockLoopbackTelemetry {
            loopbackTelemetry = mockLoopbackTelemetry
            return mockLoopbackTelemetry
        }
        return loopbackTelemetry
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
            guard initialKey.keyByteCount >= normalized.minimumKeyByteCount else {
                throw MumboE2EEError.invalidKeyLength(
                    expectedMinimum: normalized.minimumKeyByteCount,
                    actual: initialKey.keyByteCount
                )
            }
            activeE2EEKeyMaterial?.zeroize()
            activeE2EEKeyMaterial = initialKey
            hasStagedE2EEKey = true
            e2eeKeyIndex = MumboE2EEKeyMaterial.normalizedIndex(initialKey.keyIndex, ringSize: normalized.keyRingSize)
            e2eeEpoch = initialKey.epoch
        }
        e2eeConfiguration = normalized
        if case .connected = connectionState {
            hasStagedE2EEKey = false
            if let material = activeE2EEKeyMaterial, !material.isZeroized {
                if e2eeEpochController.localPublicKeyData == nil, let join = lastJoinToken {
                    e2eeEpochController.startSession(
                        roomName: join.roomName,
                        localIdentity: join.identity,
                        configuration: normalized,
                        initialKey: material
                    )
                } else {
                    e2eeEpochController.syncKeyMaterial(material, reason: .initial)
                }
            }
            syncEpochMetadataFromController()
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
        let requiredBytes = config.minimumKeyByteCount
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

        if let material = activeE2EEKeyMaterial {
            e2eeEpochController.syncKeyMaterial(material, reason: .manual)
            syncEpochMetadataFromController()
        }
        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            epochID: e2eeEpochID,
            mode: config.mode,
            reason: .manual,
            participantIdentity: lastJoinToken?.identity,
            forwardSecrecyFingerprint: e2eeForwardSecrecyFingerprint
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
        let nextEpoch = try material.ratchetForward(salt: Data(config.ratchetSalt.utf8))
        e2eeKeyIndex = targetIndex
        e2eeEpoch = nextEpoch
        e2eeEpochController.syncKeyMaterial(material, reason: .manual)
        syncEpochMetadataFromController()

        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            epochID: e2eeEpochID,
            mode: config.mode,
            reason: .manual,
            participantIdentity: participantIdentity ?? lastJoinToken?.identity,
            forwardSecrecyFingerprint: e2eeForwardSecrecyFingerprint
        )
        e2eeRotationEvents.append(event)
        onE2EEKeyRotation?(event)
        return event
    }

    @discardableResult
    public func recoverE2EEKeyMismatch() async throws -> MumboE2EEKeyRotationEvent {
        let config = e2eeConfiguration.normalized()
        guard config.enabled else {
            throw MumboE2EEError.notEnabled
        }
        if e2eeEpochController.localPublicKeyData == nil, let join = lastJoinToken {
            e2eeEpochController.startSession(
                roomName: join.roomName,
                localIdentity: join.identity,
                configuration: config,
                initialKey: activeE2EEKeyMaterial
            )
        }
        let transition = try e2eeEpochController.recoverFromKeyMismatch()
        activeE2EEKeyMaterial = transition.keyMaterial
        e2eeKeyIndex = transition.event.keyIndex
        e2eeEpoch = transition.event.epoch
        e2eeDispatchedEnvelopes.append(contentsOf: transition.envelopes)
        syncEpochMetadataFromController()
        if case .connected = connectionState {
            e2eeState = .active
        }
        e2eeRotationEvents.append(transition.event)
        onE2EEKeyRotation?(transition.event)
        return transition.event
    }

    public func clearE2EEKeys() async {
        e2eeEpochController.reset()
        activeE2EEKeyMaterial?.zeroize()
        activeE2EEKeyMaterial = nil
        hasStagedE2EEKey = false
        e2eeConfiguration = .disabled
        e2eeKeyIndex = 0
        e2eeEpoch = 0
        e2eeEpochID = nil
        e2eeForwardSecrecyFingerprint = nil
        e2eePeerCount = 0
        e2eeLastRotationReason = nil
        e2eeState = .disabled
    }

    private func syncEpochMetadataFromController() {
        e2eeEpochID = e2eeEpochController.epochID
        e2eeForwardSecrecyFingerprint = e2eeEpochController.forwardSecrecyFingerprint
        e2eePeerCount = e2eeEpochController.peerCount
        e2eeLastRotationReason = e2eeEpochController.lastRotationReason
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
        simulateDisconnect(reason: .userInitiated, forGeneration: generation)
    }

    /// Simulates a classified disconnect callback from LiveKit SDK with generation isolation.
    @discardableResult
    public func simulateDisconnect(
        reason: MumboDisconnectReason,
        forGeneration generation: UInt64? = nil
    ) -> Bool {
        if let generation, generation != connectionGeneration {
            return false
        }
        lastJoinToken = nil
        activePolicyCeilingBps = nil
        baseChannelAudioProcessingConfig = .preset(.voice)
        localAudioLevel = 0.0
        localInputMonitorLevel = 0.0
        lastDisconnectReason = reason
        mediaPlaneState = .disconnected
        if reason == .userInitiated {
            connectionState = .disconnected
        } else {
            connectionState = .failed(reason.userFacingMessage ?? "Disconnected")
        }
        onMediaStateChange?()
        onDisconnectedWithReason?(reason)
        return true
    }

    /// Simulates LiveKit SDK entering its built-in ICE/signaling reconnect loop.
    @discardableResult
    public func simulateSDKReconnecting(forGeneration generation: UInt64? = nil) -> Bool {
        if let generation, generation != connectionGeneration {
            return false
        }
        mediaPlaneState = .sdkReconnecting
        onSDKReconnecting?()
        onMediaStateChange?()
        return true
    }

    /// Simulates LiveKit SDK finishing its built-in reconnect loop cleanly.
    @discardableResult
    public func simulateSDKReconnected(forGeneration generation: UInt64? = nil) -> Bool {
        if let generation, generation != connectionGeneration {
            return false
        }
        mediaPlaneState = .connected
        onSDKReconnected?()
        onMediaStateChange?()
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

    public func setServerModerationState(muted: Bool, deafened: Bool) {
        let nextServerDeafened = deafened
        let nextServerMuted = muted || deafened
        isServerDeafened = nextServerDeafened
        isServerMuted = nextServerMuted
        if nextServerDeafened {
            isDeafened = true
            isMuted = true
            localAudioLevel = 0.0
        } else if nextServerMuted {
            isMuted = true
            localAudioLevel = 0.0
        }
        onStateChange?()
    }

    public func setMuted(_ muted: Bool) async throws {
        setMutedCallCount += 1
        if let mockSetMutedError {
            throw mockSetMutedError
        }
        let effectiveMuted = (isDeafened || isServerMuted || isServerDeafened) ? true : muted
        isMuted = effectiveMuted
        if effectiveMuted {
            localAudioLevel = 0.0
        }
    }

    public func setDeafened(_ deafened: Bool) async throws {
        setDeafenedCallCount += 1
        if let mockSetDeafenedError {
            throw mockSetDeafenedError
        }
        let effectiveDeafened = isServerDeafened ? true : deafened
        isDeafened = effectiveDeafened
        if effectiveDeafened || isServerMuted {
            isMuted = true
            localAudioLevel = 0.0
        }
    }

    public func setChannelMediaACL(_ acl: ChannelMediaACL) {
        configuredChannelMediaACL = acl
        enforceActiveMediaACL()
        onMediaStateChange?()
        onStateChange?()
    }

    public func setScreenShareEnabled(_ enabled: Bool, includeAppAudio: Bool = false) async throws {
        if let mockSetScreenShareError {
            throw mockSetScreenShareError
        }
        guard enabled else {
            isScreenShareEnabled = false
            screenShareCaptureBackend = nil
            lastScreenShareIncludeAppAudio = false
            lastScreenShareConfig = nil
            onMediaStateChange?()
            onStateChange?()
            return
        }
        guard case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        guard configuredChannelMediaACL.allowScreenShare else {
            throw MediaPublishError.screenShareNotAllowed
        }
        if let sfuACL = simulatedSFUMediaACL, !sfuACL.allowScreenShare {
            throw MediaPublishError.sfuPermissionDenied(source: .screenShare)
        }
        isScreenShareEnabled = true
        screenShareCaptureBackend = .simulated
        lastScreenShareIncludeAppAudio = includeAppAudio
        screenShareActivationCount += 1
        onMediaStateChange?()
        onStateChange?()
    }

    public func setScreenShareEnabled(_ enabled: Bool, config: ScreenShareCaptureOptionsConfig) async throws {
        lastScreenShareConfig = enabled ? config : nil
        var updated = videoPublishDefaults
        updated.screenShareFPS = config.preset.targetFPS
        updated.screenShareMaxBitrateBps = config.preset.maxBitrateBps
        updated.screenShareIncludeAppAudio = config.includeSystemAudio
        videoPublishDefaults = updated
        try await setScreenShareEnabled(enabled, includeAppAudio: config.includeSystemAudio)
    }

    public func setRemoteStreamAudioVolume(trackID: String, volume: Double) async {
        let clamped = max(0.0, min(2.0, volume.isFinite ? volume : 1.0))
        remoteStreamAudioVolumes[trackID] = clamped
        onMediaStateChange?()
        onStateChange?()
    }

    public func setRemoteStreamAudioMuted(trackID: String, muted: Bool) async {
        if muted {
            remoteStreamAudioMutedIDs.insert(trackID)
        } else {
            remoteStreamAudioMutedIDs.remove(trackID)
        }
        onMediaStateChange?()
        onStateChange?()
    }

    public func videoQoSSnapshot(for trackID: String) -> VideoQoSSnapshot? {
        mockVideoQoSSnapshots[trackID]
    }

    public func hasRenderableVideoTrack(trackID: String) -> Bool {
        mockRenderableVideoTrackIDs.contains(trackID)
    }

    public func setCameraEnabled(_ enabled: Bool) async throws {
        if let mockSetCameraError {
            throw mockSetCameraError
        }
        guard enabled else {
            isCameraEnabled = false
            onMediaStateChange?()
            onStateChange?()
            return
        }
        guard case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        guard configuredChannelMediaACL.allowVideo else {
            throw MediaPublishError.videoNotAllowed
        }
        if let sfuACL = simulatedSFUMediaACL, !sfuACL.allowVideo {
            throw MediaPublishError.sfuPermissionDenied(source: .camera)
        }
        isCameraEnabled = true
        cameraActivationCount += 1
        onMediaStateChange?()
        onStateChange?()
    }

    public func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async throws {
        guard case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        guard let idx = remoteVideoTracks.firstIndex(where: { $0.id == trackID }) else {
            throw MediaPublishError.trackNotFound(trackID: trackID)
        }
        remoteVideoTracks[idx].isSubscribed = subscribed
        onMediaStateChange?()
        onStateChange?()
    }

    /// Simulates a room recording state update (`didUpdateIsRecording:`) offline.
    public func simulateRecordingState(_ recording: Bool) {
        guard isRecording != recording else { return }
        isRecording = recording
        onRecordingStateChange?(recording)
        onStateChange?()
    }

    /// Simulates a live SFU JWT permission update (e.g., revoking screen share/camera mid-call).
    public func simulateSFUMediaACL(_ acl: ChannelMediaACL?) {
        simulatedSFUMediaACL = acl
        enforceActiveMediaACL()
        onMediaStateChange?()
        onStateChange?()
    }

    /// Simulates a remote participant publishing or updating a camera/screen-share track.
    public func simulateRemoteVideoTrack(_ track: RemoteVideoTrackInfo) {
        if let idx = remoteVideoTracks.firstIndex(where: { $0.id == track.id }) {
            remoteVideoTracks[idx] = track
        } else {
            remoteVideoTracks.append(track)
        }
        onMediaStateChange?()
        onStateChange?()
    }

    /// Simulates a remote participant unpublishing a camera/screen-share track.
    public func simulateRemoteVideoTrackRemoved(id: String) {
        remoteVideoTracks.removeAll { $0.id == id }
        onMediaStateChange?()
        onStateChange?()
    }

    private func enforceActiveMediaACL() {
        let effective = channelMediaACL
        if !effective.allowScreenShare && isScreenShareEnabled {
            isScreenShareEnabled = false
            screenShareCaptureBackend = nil
            lastScreenShareIncludeAppAudio = false
        }
        if !effective.allowVideo && isCameraEnabled {
            isCameraEnabled = false
        }
    }

    public func selectInputDevice(id: String) async throws {
        selectedInputDeviceID = MumboAudioDevice.isSystemDefaultSelection(id) ? nil : id
        onStateChange?()
    }

    public func selectOutputDevice(id: String) async throws {
        selectedOutputDeviceID = MumboAudioDevice.isSystemDefaultSelection(id) ? nil : id
        onStateChange?()
    }

    public var refreshAudioDevicesCallCount: Int = 0
    public func refreshAudioDevices() {
        refreshAudioDevicesCallCount += 1
        selectedInputDeviceID = MumboAudioDevice.resolveSelectedDeviceID(selectedInputDeviceID, in: inputDevices)
        selectedOutputDeviceID = MumboAudioDevice.resolveSelectedDeviceID(selectedOutputDeviceID, in: outputDevices)
        onStateChange?()
    }

    public func setParticipantVolume(id: String, volume: Double) async {
        let clamped = ParticipantAudioPreference.clampVolume(volume)
        if abs(clamped - ParticipantAudioPreference.defaultVolume) <= 0.000_001 {
            participantVolumes.removeValue(forKey: id)
        } else {
            participantVolumes[id] = clamped
        }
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

    public func setTransmitMode(_ mode: MumboTransmitMode) {
        lastTransmitMode = mode
    }

    public func setVADConfiguration(_ configuration: MumboVADConfiguration) {
        lastVADConfiguration = configuration
    }

    public func setInputMicGain(_ gain: Float) {
        lastInputMicGain = MumboMicGainLimiter.sanitizeGain(gain)
    }

    public func setPostVADAGCEnabled(_ enabled: Bool) {
        lastPostVADAGCEnabled = enabled
    }

    public func setInputChannelMapping(_ mapping: MumboInputChannelMapping) {
        inputChannelMapping = mapping
    }

    public func setPrioritySpeakerDuckingConfig(_ config: PrioritySpeakerDuckingConfig) {
        prioritySpeakerDuckingConfig = config
    }

    public func setPrioritySpeakerOverrides(_ participantIDs: Set<String>) {
        prioritySpeakerOverrides = participantIDs
    }

    public func setGlobalOutputVolume(_ volume: Double) {
        globalOutputVolume = MumboPreferencesStore.snapGlobalOutputVolume(volume)
    }

    public func setSpeakerOutputPreferred(_ preferred: Bool) {
        isSpeakerOutputPreferred = preferred
    }

    public func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws {
        let normalized = config.normalized()
        baseChannelAudioProcessingConfig = normalized
        audioProcessingConfig = normalized
        appliedAudioProcessingConfigs.append(normalized)
        onStateChange?()
    }

    public func setAudioQualityPreferences(_ preferences: UserAudioQualityPreferences) {
        lastAudioQualityPreferences = preferences
        let updated = baseChannelAudioProcessingConfig.applyingUserPreferences(
            preferences,
            policyCeilingBps: activePolicyCeilingBps
        )
        audioProcessingConfig = updated
        appliedAudioProcessingConfigs.append(updated)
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
        if let mockSendTextStreamError {
            throw mockSendTextStreamError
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
        if let mockSendByteStreamError {
            throw mockSendByteStreamError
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
