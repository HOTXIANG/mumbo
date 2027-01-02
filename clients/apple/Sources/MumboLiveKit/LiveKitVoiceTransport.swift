import Foundation
#if os(macOS) || os(iOS)
import AVFoundation
#endif
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif
import LiveKit
import MumboCore
#if os(iOS)
import AVFAudio
import UIKit

/// Thread-safe iOS `UIBackgroundTask` driver.
/// Ends each exact `UIBackgroundTaskIdentifier` **synchronously** inside UIKit's expiration
/// handler (preventing iOS watchdog kills) and deduplicates repeated `endTask(id:)` calls.
private final class IOSBackgroundTaskDriver: MumboBackgroundTaskDriver, @unchecked Sendable {
    private final class TaskBox: @unchecked Sendable {
        let lock = NSLock()
        var identifier: UIBackgroundTaskIdentifier = .invalid
        var ended = false

        func takeIfNotEnded() -> UIBackgroundTaskIdentifier {
            lock.lock()
            defer { lock.unlock() }
            guard !ended, identifier != .invalid else { return .invalid }
            let id = identifier
            identifier = .invalid
            ended = true
            return id
        }

        func setIdentifier(_ id: UIBackgroundTaskIdentifier) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if ended {
                return false
            }
            identifier = id
            return true
        }
    }

    private let registryLock = NSLock()
    private var boxesByRawID: [UInt64: TaskBox] = [:]

    func beginTask(named name: String, onExpiration: @escaping @Sendable () -> Void) -> UInt64? {
        let box = TaskBox()
        let beginBlock: () -> UIBackgroundTaskIdentifier = { [weak self] in
            UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                let id = box.takeIfNotEnded()
                if id != .invalid {
                    self?.removeBox(forRawID: UInt64(id.rawValue))
                    // Must execute synchronously before the expiration handler returns.
                    UIApplication.shared.endBackgroundTask(id)
                }
                onExpiration()
            }
        }
        let identifier: UIBackgroundTaskIdentifier
        if Thread.isMainThread {
            identifier = MainActor.assumeIsolated { beginBlock() }
        } else {
            identifier = DispatchQueue.main.sync {
                MainActor.assumeIsolated { beginBlock() }
            }
        }
        guard identifier != .invalid else { return nil }
        let rawID = UInt64(identifier.rawValue)
        registryLock.lock()
        let accepted = box.setIdentifier(identifier)
        if accepted {
            boxesByRawID[rawID] = box
        }
        registryLock.unlock()

        if !accepted {
            Self.endOnMainSyncIfNeeded(identifier)
            return nil
        }
        return rawID
    }

    func endTask(id: UInt64) {
        let box = removeBox(forRawID: id)
        guard let box else { return }
        let identifier = box.takeIfNotEnded()
        guard identifier != .invalid else { return }
        Self.endOnMainSyncIfNeeded(identifier)
    }

    @discardableResult
    private func removeBox(forRawID rawID: UInt64) -> TaskBox? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return boxesByRawID.removeValue(forKey: rawID)
    }

    private static func endOnMainSyncIfNeeded(_ identifier: UIBackgroundTaskIdentifier) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(identifier)
                }
            }
        }
    }
}
#endif

/// `VoiceTransport` implementation backed by `livekit/client-sdk-swift` v2.
///
/// Obeys NeoMumble's Audio Lifecycle Rule: the LiveKit `Room`, `AudioManager`
/// observer, and microphone capture are only activated when `connect(using:)` runs.
@MainActor
public final class LiveKitVoiceTransport: VoiceTransport {
    private static let chatTopic = "mumbo.chat"
    private static let meteringInterval: Duration = .milliseconds(33)
    public static let channelSwitchRPCMethod = ChannelSwitchCommand.rpcMethod
    private static let qosSamplingInterval: Duration = .seconds(2)
    private static let qosMinOnDemandIntervalNanoseconds: UInt64 = 1_000_000_000

    public private(set) var connectionState: VoiceConnectionState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var mediaPlaneState: MediaPlaneState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var lastDisconnectReason: MumboDisconnectReason?
    public private(set) var isMuted: Bool = false {
        didSet {
            if isMuted { microphoneUplink.resetFeedback() }
        }
    }
    public private(set) var isDeafened: Bool = false
    public private(set) var isServerMuted: Bool = false
    public private(set) var isServerDeafened: Bool = false
    public private(set) var localAudioLevel: Float = 0.0
    public private(set) var localInputMonitorLevel: Float = 0.0
    public var localInputMonitorDBFS: Float {
        MumboAudioDSPHelpers.normalizedToDBFS(localInputMonitorLevel)
    }
    public var isLocalInputCaptureActive: Bool {
        guard let room, case .connected = connectionState else {
            return audioSessionCoordinator.currentMode == .localMonitor
        }
        return room.localParticipant.isMicrophoneEnabled()
            && !isIdleHardwareMuted
            && !isDeafened
            && !isServerMuted
            && !isServerDeafened
            && loopbackMode != .server
            && ((inStreamAudioGatingEnabled && !hardwareMutePolicy.muteHardwareOnExplicitMute) || !isMuted)
    }
    public private(set) var participants: [MumboParticipant] = []
    public private(set) var inputDevices: [MumboAudioDevice] = []
    public private(set) var outputDevices: [MumboAudioDevice] = []
    public private(set) var selectedInputDeviceID: String?
    public private(set) var selectedOutputDeviceID: String?
    private var followsSystemDefaultInput: Bool = true
    private var followsSystemDefaultOutput: Bool = true
    public private(set) var inputChannelMapping: MumboInputChannelMapping = .default
    public var isCustomRendererEnabled: Bool {
        LiveKitAudioRackBridge.shared.isCustomRendererEnabled
    }
    public var connectionOptions: VoiceConnectionOptions = .default
    public var videoPublishDefaults: VideoPublishDefaults = .default
    public private(set) var configuredChannelMediaACL: ChannelMediaACL = .audioOnly
    private var sfuChannelMediaACL: ChannelMediaACL?
    public var channelMediaACL: ChannelMediaACL {
        if let sfuChannelMediaACL {
            return configuredChannelMediaACL.intersecting(with: sfuChannelMediaACL)
        }
        return configuredChannelMediaACL
    }
    public private(set) var isScreenShareEnabled: Bool = false
    public private(set) var isCameraEnabled: Bool = false
    public private(set) var isRecording: Bool = false
    public private(set) var loopbackMode: MumboLoopbackMode = .off {
        didSet { onStateChange?() }
    }
    public private(set) var loopbackGain: Double = MumboLoopbackDefaults.defaultGain
    public private(set) var isLoopbackActive: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var loopbackAudioLevel: Float = 0.0
    public private(set) var loopbackTelemetry: MumboLoopbackTelemetry? {
        didSet {
            onLoopbackTelemetryUpdate?(loopbackTelemetry)
            onTelemetryChange?()
        }
    }
    public var onLoopbackTelemetryUpdate: ((MumboLoopbackTelemetry?) -> Void)?
    public private(set) var screenShareCaptureBackend: ScreenShareCaptureBackend?
    public private(set) var remoteVideoTracks: [RemoteVideoTrackInfo] = []
    public private(set) var currentMediaQoS: MediaQoSSnapshot?
    private var remoteStreamAudioVolumes: [String: Double] = [:]
    private var remoteStreamAudioMutedIDs: Set<String> = []
    private var videoQoSSnapshotsByTrackID: [String: VideoQoSSnapshot] = [:]
    #if os(macOS)
    private var screenShareCaptureControllerStorage: AnyObject?
    #endif
    private let splitStreamManager = SplitNodeStreamRoomManager()
    private var splitConnectRequestGeneration: UInt64 = 0
    private var activeVoiceStreamSplit: Bool = false
    private var activeVoiceStreamNodeID: String?
    private var activeVoiceLiveRoomName: String?

    public var splitStreamState: SplitStreamRoomState {
        splitStreamManager.state
    }

    public var isStreamSplitActive: Bool {
        activeVoiceStreamSplit || splitStreamManager.isActive
    }

    public var activeVoiceServerURL: String? {
        activeServerURL.isEmpty ? nil : activeServerURL
    }

    public var activeStreamServerURL: String? {
        splitStreamManager.activeStreamURL
    }

    public func connectSplitStreamRoom(using liveToken: LiveStreamTokenResponse) async throws {
        splitConnectRequestGeneration &+= 1
        let expectedSplitGen = splitConnectRequestGeneration
        splitStreamManager.onStateChange = { [weak self] _ in
            self?.onMediaStateChange?()
            self?.onStateChange?()
        }
        splitStreamManager.onMediaChange = { [weak self] in
            self?.rebuildParticipants()
        }
        splitStreamManager.setParentDeafened(isDeafened)
        try await splitStreamManager.connect(
            using: liveToken,
            videoPublishDefaults: videoPublishDefaults,
            connectionOptions: connectionOptions
        )
        guard expectedSplitGen == splitConnectRequestGeneration,
              splitStreamManager.isConnected,
              splitStreamManager.state.liveRoomName == liveToken.roomName,
              splitStreamManager.state.streamNodeID == liveToken.streamNodeID else {
            return
        }
        activeVoiceStreamSplit = true
        activeVoiceStreamNodeID = liveToken.streamNodeID
        activeVoiceLiveRoomName = liveToken.roomName
        rebuildParticipants()
    }

    public func disconnectSplitStreamRoom() async {
        splitConnectRequestGeneration &+= 1
        await splitStreamManager.disconnect()
        if isScreenShareEnabled && activeVoiceStreamSplit {
            isScreenShareEnabled = false
            screenShareCaptureBackend = nil
        }
        rebuildParticipants()
    }
    public var rackMeterSnapshot: MumboAudioRackMeterSnapshot {
        let base = LiveKitAudioRackBridge.shared.meterSnapshot()
        #if os(macOS) || os(iOS)
        if room == nil,
           audioSessionCoordinator.currentMode == .localMonitor,
           let mon = localMonitorDriver?.levelSnapshot(),
           mon.hasFrames {
            return MumboAudioRackMeterSnapshot(
                inputRMS: mon.rms,
                inputPeak: mon.peak,
                outputRMS: base.outputRMS,
                outputPeak: base.outputPeak,
                activeInputPlugins: base.activeInputPlugins,
                activeMasterPlugins: base.activeMasterPlugins,
                sampleRateHz: mon.sampleRateHz,
                bufferFrames: mon.frameCount,
                sidetoneRMS: base.sidetoneRMS,
                sidetonePeak: base.sidetonePeak,
                activeSidetonePlugins: base.activeSidetonePlugins,
                masterBus2RMS: base.masterBus2RMS,
                masterBus2Peak: base.masterBus2Peak,
                activeMasterBus2Plugins: base.activeMasterBus2Plugins,
                sidetoneEnabled: base.sidetoneEnabled,
                masterBus1Enabled: base.masterBus1Enabled,
                masterBus2Enabled: base.masterBus2Enabled,
                inputPreFaderRMS: mon.rms,
                masterBus1DuckGain: base.masterBus1DuckGain,
                masterBus2DuckGain: base.masterBus2DuckGain,
                masterBus1SidechainActive: base.masterBus1SidechainActive,
                masterBus2SidechainActive: base.masterBus2SidechainActive
            )
        }
        #endif
        return base
    }
    public private(set) var audioProcessingConfig: AudioProcessingConfig = .preset(.voice) {
        didSet {
            if !audioProcessingConfig.supportsMicrophoneAdaptation {
                microphoneUplink = MicrophoneUplinkPolicy()
            }
        }
    }
    public private(set) var audioProcessingBackendStatus: AudioProcessingBackendStatus? {
        didSet {
            guard audioProcessingBackendStatus != oldValue else { return }
            onStateChange?()
        }
    }
    private var preferredPostVADAGCEnabled: Bool = true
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
    public var onStateChange: (() -> Void)?
    public var onTelemetryChange: (() -> Void)?
    public var onMediaStateChange: (() -> Void)?
    public var onRecordingStateChange: ((Bool) -> Void)?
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
    public var onAudioHealthWarning: ((String) -> Void)?
    public var onAudioRouteFallback: ((String) -> Void)?
    public private(set) var lastJoinTimingSnapshot: MumboJoinTimingSnapshot?
    public var onJoinTimingSnapshot: ((MumboJoinTimingSnapshot) -> Void)?
    /// When `true` (default), cold connects run `setRecordingAlwaysPreparedMode(true)` off `@MainActor`
    /// concurrently with `Room.connect(...)` after acquiring `.activeCall`.
    /// Set to `false` as a safety-valve fallback if iOS hardware exhibits `AVAudioSession` / WebRTC worker
    /// contention; warm-up still runs off `@MainActor` before `Room.connect(...)`.
    public var overlapAudioPrepareWithRoomConnect: Bool = true
    public var onAudioEngineSwitchDiagnostics: ((AudioEngineSwitchDiagnostics) -> Void)? {
        get { audioEngineLifecycle.onDiagnostics }
        set { audioEngineLifecycle.onDiagnostics = newValue }
    }
    internal private(set) var audioDeviceRefreshCount: Int = 0
    private var pendingServerConnectMs: Double = 0
    private var pendingTokenMintMs: Double = 0
    private var pendingTokenServerTiming: MumboTokenServerTiming?
    private var activeMicPublishTask: Task<Void, Never>?
    private var lastPrewarmedOrigin: String?
    private let prewarmConnectionHandler: (@Sendable (String) -> Void)?
    public private(set) var globalOutputVolume: Double = MumboPreferencesStore.globalOutputVolumeDefault
    public private(set) var isSpeakerOutputPreferred: Bool = true
    public var audioHealthLatencySnapshot: (input: MumboAudioLatencyHistogramSnapshot, output: MumboAudioLatencyHistogramSnapshot) {
        let tracker = LiveKitAudioRackBridge.shared.healthTracker
        return (input: tracker.latencySnapshot(for: .input), output: tracker.latencySnapshot(for: .output))
    }
    public var currentAudioHealth: MumboAudioHealthSnapshot? {
        let tracker = LiveKitAudioRackBridge.shared.healthTracker
        let snap = tracker.snapshot()
        let inLat = tracker.latencySnapshot(for: .input)
        let outLat = tracker.latencySnapshot(for: .output)
        guard healthWatchdog.isActiveCall || snap.isMonitoring || inLat.sampleCount > 0 || outLat.sampleCount > 0 else {
            return nil
        }
        let now = mumboMonotonicNowNs()
        let inputBaseline = max(snap.monitoringStartedUptimeNs, snap.lastInputCallbackUptimeNs)
        let outputBaseline = max(snap.monitoringStartedUptimeNs, snap.lastOutputCallbackUptimeNs)
        let inputAgeMs: UInt64? = snap.isMonitoring ? ((now >= inputBaseline ? now - inputBaseline : 0) / 1_000_000) : nil
        let outputAgeMs: UInt64? = snap.isMonitoring ? ((now >= outputBaseline ? now - outputBaseline : 0) / 1_000_000) : nil
        let remainingRecoveryMs = healthWatchdog.nextRecoveryAllowedAtUptimeNs > now
            ? ((healthWatchdog.nextRecoveryAllowedAtUptimeNs - now) / 1_000_000)
            : 0
        let watchdog = MumboAudioWatchdogSnapshot(
            isActive: healthWatchdog.isActiveCall,
            isMonitoring: snap.isMonitoring,
            stallThresholdMs: healthWatchdog.stallThresholdNs / 1_000_000,
            stalledDirections: Array(healthWatchdog.stalledDirections),
            backoffAttempt: healthWatchdog.backoffAttempt,
            nextRecoveryAllowedInMs: remainingRecoveryMs,
            alertEmitted: healthWatchdog.didEmitAlertForCurrentEpisode,
            inputMsSinceLastCallback: inputAgeMs,
            outputMsSinceLastCallback: outputAgeMs
        )
        return MumboAudioHealthSnapshot(
            watchdog: watchdog,
            inputLatency: inLat,
            outputLatency: outLat,
            updatedAt: MediaQoSSnapshot.iso8601Now()
        )
    }
    public var chatTransportMode: MumboChatTransportMode = .textStream
    public let audioSessionCoordinator: MumboAudioSessionCoordinator
    let audioEngineLifecycle: AudioEngineLifecycleCoordinator
    #if os(iOS)
    /// Decides whether CallKit or LiveKit activates the audio session during a call.
    public let callAudioSession: MumboCallAudioSession
    #endif
    public var inStreamAudioGatingEnabled: Bool = true
    public var hardwareMutePolicy: MumboHardwareMutePolicy = .default

    private var room: Room?
    private var delegateProxy: RoomDelegateProxy?
    private var e2eeKeyProvider: BaseKeyProvider?
    private var activeE2EEKeyMaterial: MumboE2EEKeyMaterial?
    private var e2eeParticipantIDsWithKeys: Set<String> = []
    private var hasStagedE2EEKey: Bool = false
    private let e2eeEpochController = MumboE2EEEpochController()
    private var e2eeEpochRotationTask: Task<Void, Never>?
    private var meteringTask: Task<Void, Never>?
    private var localLevelSmoother = MumboAudioLevelSmoother(ballistics: .local)
    private var localInputMonitorSmoother = MumboAudioLevelSmoother(ballistics: .local)
    private var remoteLevelSmoothers: [String: MumboAudioLevelSmoother] = [:]
    private var lastMeterPollUptimeNs: UInt64 = 0
    private var remoteMixSilenceSeconds: TimeInterval = 0.0
    private var healthWatchdogTask: Task<Void, Never>?
    private var healthWatchdog = MumboAudioHealthWatchdog()
    private var bluetoothMuteLock = MumboBluetoothMuteIntentLock()
    private var routeChangeDebouncer = MumboAudioRouteChangeDebouncer()
    private var routeDebounceTask: Task<Void, Never>?
    private var lastKnownSelectedInputName: String?
    private var lastKnownSelectedOutputName: String?
    private var currentTransmitMode: MumboTransmitMode = .vad
    private var isPTTActive: Bool = false

    private var isLocalInputSuppressed: Bool {
        isMuted || isDeafened || isServerMuted || isServerDeafened || (currentTransmitMode == .ptt && !isPTTActive)
    }
    private var isEffectiveInputMuted: Bool {
        isMuted || isDeafened || isServerMuted || isServerDeafened
    }
    public var isHardwareMuteSyncSupported: Bool {
        hardwareMuteSync.isSupported
    }
    private var hardwareMuteSync: MumboHardwareMuteSyncStateMachine = {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            return MumboHardwareMuteSyncStateMachine(isSupported: true)
        }
        #endif
        return MumboHardwareMuteSyncStateMachine(isSupported: false)
    }()
    private var isIdleHardwareMuted: Bool = false
    #if os(iOS)
    private var routeChangeObserver: NSObjectProtocol?
    private var inputMuteChangeObserver: NSObjectProtocol?
    #endif
    private var qosSamplingTask: Task<Void, Never>?
    private var microphoneUplink = MicrophoneUplinkPolicy()
    private var lastQoSSampleUptime: UInt64 = 0
    private var switchTask: Task<Void, Never>?
    private var connectionGeneration: UInt64 = 0
    private var activeChannelID: String = ""
    private var activeRoomName: String = ""
    private var noiseCancellationProvider: (any NoiseCancellationProvider)?
    private var ncProcessor: LiveKitNoiseCancellationProcessor?
    private let audioRepublishCoordinator = AudioRepublishCoordinator()
    private var lastPublishedAudioConfig: AudioProcessingConfig? {
        get { audioRepublishCoordinator.lastPublishedConfig }
        set { audioRepublishCoordinator.markPublished(newValue) }
    }
    private var baseChannelAudioProcessingConfig: AudioProcessingConfig = .preset(.voice)
    private var activePolicyCeilingBps: Int?
    private var userAudioQualityPreferences: UserAudioQualityPreferences?
    private var activeServerURL: String = ""
    private var lastIdentity: String = ""
    private var lastDisplayName: String = ""
    private var switchValidator = ChannelSwitchValidator()
    private static let duckingTickInterval: Duration = .milliseconds(16)
    private var participantVolumes: [String: Double] = [:]
    private var locallyMutedParticipantIDs: Set<String> = []
    private var downlinkAudioRouting: MumboDownlinkAudioRouting = .defaultDirect
    public var downlinkAudioStatus: MumboAudioMixStatus {
        downlinkAudioRouting.status
    }
    public var onDownlinkAudioMixEvent: ((MumboDownlinkAudioTransportEvent) -> Void)?
    private var audioSubscriptionReconcileTask: Task<Void, Never>?
    private var audioSubscriptionReconcileState = MumboAudioSubscriptionReconcileState()
    private var prioritySpeakerOverrides: Set<String> = []
    private var duckingController = PrioritySpeakerDuckingController()
    private var duckingEnvelopeTask: Task<Void, Never>?
    private var volumeGeneration: UInt64 = 0
    private var latestVolumeGenerationByTrack: [ObjectIdentifier: UInt64] = [:]
    private var volumeUpdateTask: Task<Void, Never>?
    private var localDataTracksByName: [String: LocalDataTrack] = [:]
    private var remoteDataTrackTasksBySID: [String: Task<Void, Never>] = [:]
    private var pendingRPCHandlers: [String: MumboRPCHandler] = [:]
    private let reconnectBackgroundTask: MumboReconnectBackgroundTaskController
    public var isReconnectBackgroundTaskActive: Bool {
        reconnectBackgroundTask.isActive
    }
    private var isChannelUplinkPaused: Bool = false
    private var isLoopbackOutputMuted: Bool = false
    private var loopbackGeneration: UInt64 = 0
    private var loopbackPublisherRoom: Room?
    private var loopbackSubscriberRoom: Room?
    private var loopbackPublisherProxy: LoopbackRoomDelegateProxy?
    private var loopbackSubscriberProxy: LoopbackRoomDelegateProxy?
    private var loopbackTelemetryTask: Task<Void, Never>?
    private var loopbackMeterTask: Task<Void, Never>?
    private var loopbackLevelSmoother = MumboAudioLevelSmoother(ballistics: .local)
    private var loopbackActiveProfile: ChannelAudioProfile?
    #if os(macOS) || os(iOS)
    private let localLoopbackEngineHolder = LoopbackEngineHolder()
    #endif
    private let localLoopbackRenderAtomics = LoopbackRenderAtomics(defaultGain: Float(MumboLoopbackDefaults.defaultGain))
    #if os(macOS) || os(iOS)
    private let localMonitorDriver: LocalMonitorAudioEngineDriver?
    #endif
    private var localMonitorMeteringTask: Task<Void, Never>?
    private var lastLocalMonitorPollUptimeNs: UInt64 = 0
    private var isObservingAudioDevices: Bool = false
    private let systemOutputObserver = MumboSystemOutputEngineObserver()
    private let streamConcurrencyGate = MumboStreamConcurrencyGate(maxConcurrent: MumboStreamLimits.maxConcurrentStreams)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    deinit {
        reconnectBackgroundTask.end()
        localMonitorMeteringTask?.cancel()
        audioSessionCoordinator.setModeChangeHandler(nil)
        systemOutputObserver.detachIfAttached()
        #if os(macOS) || os(iOS)
        localMonitorDriver?.stopLocalMonitor()
        localLoopbackEngineHolder.stopAndDetach()
        #endif
    }

    public init(
        connectionOptions: VoiceConnectionOptions = .default,
        audioSessionCoordinator: MumboAudioSessionCoordinator? = nil,
        backgroundTaskDriver: (any MumboBackgroundTaskDriver)? = nil,
        audioEngineAlwaysPreparedDriver: (any AudioEngineAlwaysPreparedDriver)? = nil,
        prewarmConnectionHandler: (@Sendable (String) -> Void)? = nil
    ) {
        self.connectionOptions = connectionOptions
        self.prewarmConnectionHandler = prewarmConnectionHandler
        self.systemOutputObserver.onLayoutChanged = {
            LiveKitAudioRackBridge.shared.refreshSidetoneOutputRoute()
        }
        self.audioEngineLifecycle = AudioEngineLifecycleCoordinator(
            driver: audioEngineAlwaysPreparedDriver ?? LiveKitAudioEngineAlwaysPreparedDriver()
        )
        #if os(iOS)
        let callAudioSession = MumboCallAudioSession(backend: LiveKitCallAudioBackend())
        self.callAudioSession = callAudioSession
        #endif
        #if os(macOS) || os(iOS)
        let ownedMonitorDriver: LocalMonitorAudioEngineDriver? = audioSessionCoordinator == nil
            ? LocalMonitorAudioEngineDriver(
                inputGate: LiveKitAudioRackBridge.shared.inputGate,
                inputChannelMapping: LiveKitAudioRackBridge.shared.inputChannelMapping
            )
            : nil
        #if os(iOS)
        ownedMonitorDriver?.callAudioSession = callAudioSession
        #endif
        self.localMonitorDriver = ownedMonitorDriver
        if let audioSessionCoordinator {
            self.audioSessionCoordinator = audioSessionCoordinator
        } else if let ownedMonitorDriver {
            self.audioSessionCoordinator = MumboAudioSessionCoordinator(driver: ownedMonitorDriver)
        } else {
            self.audioSessionCoordinator = MumboAudioSessionCoordinator()
        }
        #else
        self.audioSessionCoordinator = audioSessionCoordinator ?? MumboAudioSessionCoordinator()
        #endif

        #if os(iOS)
        self.reconnectBackgroundTask = MumboReconnectBackgroundTaskController(
            driver: backgroundTaskDriver ?? IOSBackgroundTaskDriver()
        )
        #else
        self.reconnectBackgroundTask = MumboReconnectBackgroundTaskController(
            driver: backgroundTaskDriver
        )
        #endif

        self.audioSessionCoordinator.setModeChangeHandler { [weak self] mode in
            Task { @MainActor [weak self] in
                self?.handleAudioSessionModeChanged(mode)
            }
        }
    }

    /// Case-sensitive exact match identifying the hidden `mumbo-mixer` service participant (ADR-0009).
    public static func isMixerServiceParticipant(
        _ identity: String?,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> Bool {
        LiveKitAudioMixPolicy.isMixerServiceParticipant(identity, mixerIdentity: mixerIdentity)
    }

    private func isActiveMixerParticipant(_ identity: String?) -> Bool {
        Self.isMixerServiceParticipant(identity, mixerIdentity: downlinkAudioRouting.mixerIdentity)
    }

    public static func makeConnectOptions(
        from options: VoiceConnectionOptions,
        autoSubscribe: Bool = false
    ) -> ConnectOptions {
        ConnectOptions(
            autoSubscribe: autoSubscribe,
            reconnectAttempts: options.autoReconnect ? 10 : 0,
            iceTransportPolicy: options.forceRelay ? .relay : .all
        )
    }

    /// Begins retaining an iOS `UIBackgroundTask` during reconnect (idempotent).
    public func beginReconnectBackgroundTask() {
        reconnectBackgroundTask.begin()
    }

    /// Ends any active reconnect `UIBackgroundTask` (idempotent).
    public func endReconnectBackgroundTask() {
        reconnectBackgroundTask.end()
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        try await connect(
            using: joinToken,
            preserveParticipantAudioSettings: false,
            preserveAudioSession: false
        )
    }

    public func switchChannel(
        using joinToken: JoinTokenResponse,
        preserveAudioSession: Bool,
        preserveParticipantAudioSettings: Bool
    ) async throws {
        try await connect(
            using: joinToken,
            preserveParticipantAudioSettings: preserveParticipantAudioSettings,
            preserveAudioSession: preserveAudioSession
        )
    }

    public func prepareAudioIntent(muted: Bool, deafened: Bool) {
        let effectiveDeafened = isServerDeafened ? true : deafened
        let effectiveMuted = (effectiveDeafened || isServerMuted) ? true : muted
        isDeafened = effectiveDeafened
        isMuted = effectiveMuted
        if effectiveMuted || effectiveDeafened {
            isIdleHardwareMuted = false
            localAudioLevel = 0.0
            localLevelSmoother.reset()
        }
        setLoopbackOutputMuted(effectiveDeafened)
        bluetoothMuteLock.userExplicitlySetMute(effectiveMuted)
        LiveKitAudioRackBridge.shared.inputGate.setDeafened(effectiveDeafened)
        if !effectiveDeafened {
            LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(effectiveMuted)
        }
    }

    public func setJoinContextTiming(
        serverConnectMs: Double?,
        tokenMintMs: Double?,
        serverTiming: MumboTokenServerTiming?
    ) {
        pendingServerConnectMs = serverConnectMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        pendingTokenMintMs = tokenMintMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        pendingTokenServerTiming = serverTiming
    }

    /// Best-effort DNS/TCP/TLS pre-warm for the LiveKit endpoint origin without touching `AudioManager.shared`.
    public func prewarmConnection(url: String) {
        guard let origin = ChannelSwitchTransition.normalizedServerOriginKey(for: url),
              origin != lastPrewarmedOrigin else {
            return
        }
        lastPrewarmedOrigin = origin
        if let prewarmConnectionHandler {
            prewarmConnectionHandler(origin)
            return
        }
        Task.detached(priority: .utility) {
            let dummyRoom = Room()
            try? await dummyRoom.prepareConnection(url: origin)
        }
    }

    private func recordSwitchDiagnostics(_ diagnostics: AudioEngineSwitchDiagnostics) {
        audioEngineLifecycle.recordSwitchDiagnostics(diagnostics)
        let snapshot = diagnostics.toJoinTimingSnapshot()
        lastJoinTimingSnapshot = snapshot
        onJoinTimingSnapshot?(snapshot)
    }

    // MARK: - Microphone Authorization Preflight

    public static func currentMicrophonePermissionStatus() -> MicrophonePermissionStatus {
        #if os(macOS) || os(iOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .denied
        }
        #else
        return .authorized
        #endif
    }

    private func ensureMicrophoneAuthorization(requestIfNeeded: Bool) async throws {
        let status = Self.currentMicrophonePermissionStatus()
        switch status {
        case .authorized:
            return
        case .denied:
            throw MicrophonePermissionError.denied
        case .restricted:
            throw MicrophonePermissionError.restricted
        case .notDetermined:
            #if os(macOS) || os(iOS)
            guard requestIfNeeded else {
                throw MicrophonePermissionError.denied
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                throw MicrophonePermissionError.error(for: Self.currentMicrophonePermissionStatus()) ?? .denied
            }
            #else
            return
            #endif
        }
    }

    private static func mapMicrophoneErrorIfNeeded(_ error: Error) -> Error {
        if error is MicrophonePermissionError {
            return error
        }
        if let mapped = MicrophonePermissionError.error(for: currentMicrophonePermissionStatus()) {
            return mapped
        }
        return error
    }

    private func shouldEnableMicrophoneCapture() -> Bool {
        if isDeafened || isServerMuted || isServerDeafened || isIdleHardwareMuted || isChannelUplinkPaused || loopbackMode == .server {
            return false
        }
        return inStreamAudioGatingEnabled ? true : !isMuted
    }

    private func connect(
        using joinToken: JoinTokenResponse,
        preserveParticipantAudioSettings: Bool,
        preserveAudioSession: Bool = false
    ) async throws {
        let connectFlowStartNs = mumboMonotonicNowNs()
        let serverConnectMs = pendingServerConnectMs
        let tokenMintMs = pendingTokenMintMs
        let serverTiming = pendingTokenServerTiming
        pendingServerConnectMs = 0
        pendingTokenMintMs = 0
        pendingTokenServerTiming = nil

        activeMicPublishTask?.cancel()
        activeMicPublishTask = nil

        isIdleHardwareMuted = false
        let shouldEnableMic = shouldEnableMicrophoneCapture()
        let micPermissionStartNs = mumboMonotonicNowNs()
        if shouldEnableMic {
            let preflightGeneration = connectionGeneration
            try await ensureMicrophoneAuthorization(requestIfNeeded: true)
            guard preflightGeneration == connectionGeneration else {
                return
            }
        }
        let micPermissionMs = shouldEnableMic
            ? AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: micPermissionStartNs)
            : 0.0

        connectionGeneration &+= 1
        let expectedGeneration = connectionGeneration
        resetAudioSubscriptionReconciliation()
        audioEngineLifecycle.beginGeneration(expectedGeneration)

        if !preserveParticipantAudioSettings {
            participantVolumes.removeAll()
            locallyMutedParticipantIDs.removeAll()
        }

        let priorPublishedAudioConfig = lastPublishedAudioConfig
        let priorPolicyCeilingBps = activePolicyCeilingBps

        let baseConfig = audioProcessingConfig.resolved(for: joinToken)
        baseChannelAudioProcessingConfig = baseConfig
        activePolicyCeilingBps = joinToken.resolvedAudioPreset?.policyMaxBitrateBps
            ?? baseConfig.profile.policyMaxBitrateBps
        let effectiveConfig = audioProcessingConfig.resolved(
            for: joinToken,
            userPreferences: userAudioQualityPreferences
        )
        audioProcessingConfig = effectiveConfig
        syncPostVADAGCState()

        let previousRoom = room
        let previousProxy = delegateProxy
        let previousKeyProvider = e2eeKeyProvider
        let previousParticipantIDs = e2eeParticipantIDsWithKeys

        let isSameOriginWarmSwitch: Bool = {
            guard preserveAudioSession,
                  previousRoom != nil,
                  loopbackMode == .off,
                  audioSessionCoordinator.activeLeases.contains(.activeCall),
                  ChannelSwitchTransition.isSameServerOrigin(activeServerURL, joinToken.url) else {
                return false
            }
            switch connectionState {
            case .connected, .connecting:
                return true
            case .disconnected, .failed:
                return false
            }
        }()

        microphoneUplink.beginPublication(
            samePath: isSameOriginWarmSwitch && !lastIdentity.isEmpty && lastIdentity == joinToken.identity
        )

        // On same-origin warm switches, keep always-prepared recording warm BEFORE spawning previousRoom
        // teardown so the 1 -> 0 -> 1 track transition never stops CoreAudio / AVAudioEngine.
        // On cold connects, defer prepareIfNeeded until after acquiring `.activeCall` so it runs off
        // `@MainActor` concurrently with `newRoom.connect(...)` (without touching AudioManager while idle).
        var warmPrepareAction: AudioEngineAlwaysPreparedAction?
        var warmPrepareMs: Double = 0
        if isSameOriginWarmSwitch {
            let prepareStartNs = mumboMonotonicNowNs()
            warmPrepareAction = await audioEngineLifecycle.prepareIfNeeded(
                generation: expectedGeneration,
                shouldEnableMic: shouldEnableMic,
                config: effectiveConfig,
                isWarmSwitch: true
            )
            warmPrepareMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: prepareStartNs)
            guard expectedGeneration == connectionGeneration else {
                return
            }
        }

        // Keep OS .activeCall lease and LiveKitAudioRackBridge delegates warm on same-server switches;
        // perform full detach/teardown on cold connects, server/identity switches, loopback, or error recovery.
        let preserveToken: MumboAudioPreserveToken?
        if isSameOriginWarmSwitch {
            preserveToken = audioSessionCoordinator.beginPreserveHandoff(from: .activeCall, to: .activeCall)
            LiveKitAudioRackBridge.shared.resetTransientMeters()
            stopHealthWatchdog()
            stopObservingRouteChanges()
            stopObservingHardwareInputMuteChanges()
            stopQoSSamplingLoop()
            stopMeteringLoop()
            resetRemoteVolumeQueue()
        } else {
            preserveToken = nil
            detachNoiseCancellationProcessor()
            LiveKitAudioRackBridge.shared.detachProcessors()
            stopHealthWatchdog()
            stopObservingRouteChanges()
            stopObservingHardwareInputMuteChanges()
            hardwareMuteSync.setCallActive(false, effectiveMuted: isEffectiveInputMuted)
            stopQoSSamplingLoop()
            stopMeteringLoop()
            resetRemoteVolumeQueue()
        }

        let effectiveE2EE = resolveE2EEConfiguration(for: joinToken)
        let stagedKeyForConnect = hasStagedE2EEKey
        hasStagedE2EEKey = false

        // Clean up any prior room's E2EE provider synchronously BEFORE starting newRoom or
        // overlapping teardown so zero un-zeroized key material can ever bleed across rooms.
        if let previousRoom {
            previousRoom.setE2EEEnabled(false)
        }
        if let previousKeyProvider {
            Self.zeroizeProvider(previousKeyProvider, participantIDs: previousParticipantIDs)
        }
        stopE2EEEpochRotationLoop()
        e2eeParticipantIDsWithKeys.removeAll()
        e2eeKeyProvider = nil

        if !effectiveE2EE.enabled || (previousRoom != nil && !stagedKeyForConnect) {
            activeE2EEKeyMaterial?.zeroize()
            activeE2EEKeyMaterial = nil
        }

        e2eeConfiguration = effectiveE2EE
        let encryptionOptions: EncryptionOptions?
        let preparedKeyProvider: BaseKeyProvider?
        if effectiveE2EE.enabled {
            let provider = BaseKeyProvider(options: Self.makeKeyProviderOptions(from: effectiveE2EE))
            e2eeEpochController.startSession(
                roomName: joinToken.roomName,
                localIdentity: joinToken.identity,
                configuration: effectiveE2EE,
                initialKey: activeE2EEKeyMaterial
            )
            if let material = activeE2EEKeyMaterial, !material.isZeroized {
                applyKeyMaterial(
                    material,
                    to: provider,
                    config: effectiveE2EE,
                    participantID: effectiveE2EE.sharedKeyMode ? nil : joinToken.identity
                )
                e2eeKeyIndex = provider.getCurrentKeyIndex()
                e2eeEpoch = material.epoch
            } else {
                e2eeKeyIndex = 0
                e2eeEpoch = 0
            }
            syncE2EEEpochMetadata()
            preparedKeyProvider = provider
            encryptionOptions = EncryptionOptions(keyProvider: provider, encryptionType: .gcm)
        } else {
            stopE2EEEpochRotationLoop()
            e2eeEpochController.reset()
            syncE2EEEpochMetadata()
            preparedKeyProvider = nil
            encryptionOptions = nil
            e2eeKeyIndex = 0
            e2eeEpoch = 0
        }

        let roomOptions = RoomOptions(
            defaultCameraCaptureOptions: Self.makeCameraCaptureOptions(from: videoPublishDefaults),
            defaultScreenShareCaptureOptions: Self.makeScreenShareCaptureOptions(
                from: videoPublishDefaults,
                includeAppAudio: videoPublishDefaults.screenShareIncludeAppAudio
            ),
            defaultAudioCaptureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: effectiveConfig),
            defaultVideoPublishOptions: Self.makeVideoPublishOptions(from: videoPublishDefaults),
            defaultAudioPublishOptions: LiveKitAudioProfileMapper.makePublishOptions(
                from: effectiveConfig,
                policyCeilingBps: activePolicyCeilingBps
            ),
            adaptiveStream: videoPublishDefaults.adaptiveStream,
            dynacast: videoPublishDefaults.dynacast,
            encryptionOptions: encryptionOptions,
            singlePeerConnection: connectionOptions.singlePeerConnection
        )
        let newRoom = Room(roomOptions: roomOptions)
        let proxy = RoomDelegateProxy(owner: self)
        newRoom.add(delegate: proxy)

        self.room = newRoom
        self.delegateProxy = proxy
        self.e2eeKeyProvider = preparedKeyProvider
        self.activeChannelID = joinToken.channelID
        self.activeRoomName = joinToken.roomName
        self.activeServerURL = joinToken.url
        if let resolvedOrigin = ChannelSwitchTransition.normalizedServerOriginKey(for: joinToken.url) {
            self.lastPrewarmedOrigin = resolvedOrigin
        }
        let splitDecision = SplitStreamRoutingDecision.evaluate(
            activeVoiceURL: nil,
            nextVoiceURL: joinToken.url,
            previousStreamSplit: activeVoiceStreamSplit,
            previousStreamNodeID: activeVoiceStreamNodeID,
            previousLiveRoomName: activeVoiceLiveRoomName,
            previousStreamConnected: splitStreamManager.isConnected,
            nextStreamSplit: joinToken.isStreamSplit,
            nextStreamNodeID: joinToken.streamNodeID,
            nextLiveRoomName: joinToken.effectiveLiveRoomName
        )
        if splitDecision.shouldDisconnectSecondaryStreamRoom {
            await splitStreamManager.disconnect()
        }
        activeVoiceStreamSplit = joinToken.isStreamSplit
        activeVoiceStreamNodeID = joinToken.streamNodeID
        activeVoiceLiveRoomName = joinToken.effectiveLiveRoomName
        self.lastIdentity = joinToken.identity
        self.lastDisplayName = joinToken.displayName
        self.configuredChannelMediaACL = .audioOnly
        self.sfuChannelMediaACL = nil
        self.isScreenShareEnabled = false
        self.isCameraEnabled = false
        self.screenShareCaptureBackend = nil
        self.remoteVideoTracks = []
        self.participants = []
        self.localAudioLevel = 0.0
        self.localInputMonitorLevel = 0.0
        self.localInputMonitorSmoother.reset()
        self.lastDisconnectReason = nil
        self.mediaPlaneState = .connecting
        self.connectionState = .connecting(roomName: joinToken.roomName)

        if let previousRoom {
            if isSameOriginWarmSwitch {
                // Synchronously detach delegate and clear transport-owned data-track references
                // so the background teardown task only touches `previousRoom` and value snapshots.
                cancelDataTrackSubscriptions()
                for track in localDataTracksByName.values {
                    track.unpublish()
                }
                localDataTracksByName.removeAll()
                if let previousProxy {
                    previousRoom.remove(delegate: previousProxy)
                }
                let textTopics = MumboRealtimeTopics.defaultTextTopics
                let byteTopics = MumboRealtimeTopics.defaultByteTopics
                let rpcMethods = Array(pendingRPCHandlers.keys)
                let switchMethod = Self.channelSwitchRPCMethod
                Task.detached(priority: .utility) {
                    await Self.unregisterRoomHandlersOnly(
                        on: previousRoom,
                        textTopics: textTopics,
                        byteTopics: byteTopics,
                        rpcMethods: rpcMethods,
                        switchMethod: switchMethod
                    )
                    await previousRoom.disconnect()
                }
            } else {
                await cleanupStructuredHandlers(on: previousRoom)
                if let previousProxy {
                    previousRoom.remove(delegate: previousProxy)
                }
                await previousRoom.unregisterRpcMethod(Self.channelSwitchRPCMethod)
                await previousRoom.disconnect()
            }
        }

        guard expectedGeneration == connectionGeneration, self.room === newRoom else {
            if let preserveToken {
                audioSessionCoordinator.cancelPreserveHandoff(preserveToken)
            }
            _ = await audioEngineLifecycle.disableIfOwned(generation: expectedGeneration, reason: "superseded_after_detach")
            newRoom.remove(delegate: proxy)
            await newRoom.disconnect()
            return
        }

        startObservingAudioDevices()
        refreshAudioDevices()
        routeChangeDebouncer.setBaseline(currentRouteFingerprint())
        #if os(iOS)
        AudioManager.shared.isSpeakerOutputPreferred = isSpeakerOutputPreferred
        #endif

        var coldPrepareTask: Task<(action: AudioEngineAlwaysPreparedAction, prepareMs: Double), Never>?
        do {
            // 4-whitelist serial ownership handoff: reclaim any local monitor engine BEFORE LiveKit owns AudioManager.
            // On warm same-server switches, consume the preserve token to retain `.activeCall` without stop/reopen.
            do {
                try audioSessionCoordinator.acquire(
                    .activeCall,
                    preserveToken: preserveToken,
                    skipPermissionCheck: !shouldEnableMic
                )
            } catch MumboAudioSessionError.microphonePermissionDenied {
                if let preserveToken {
                    audioSessionCoordinator.cancelPreserveHandoff(preserveToken)
                }
                throw MicrophonePermissionError.denied
            } catch MumboAudioSessionError.microphonePermissionRestricted {
                if let preserveToken {
                    audioSessionCoordinator.cancelPreserveHandoff(preserveToken)
                }
                throw MicrophonePermissionError.restricted
            } catch {
                if let preserveToken {
                    audioSessionCoordinator.cancelPreserveHandoff(preserveToken)
                }
                throw error
            }

            if !isSameOriginWarmSwitch {
                let lifecycle = self.audioEngineLifecycle
                if overlapAudioPrepareWithRoomConnect {
                    coldPrepareTask = Task { @MainActor in
                        let prepareStartNs = mumboMonotonicNowNs()
                        let action = await lifecycle.prepareIfNeeded(
                            generation: expectedGeneration,
                            shouldEnableMic: shouldEnableMic,
                            config: effectiveConfig,
                            isWarmSwitch: false
                        )
                        return (
                            action: action,
                            prepareMs: AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: prepareStartNs)
                        )
                    }
                } else {
                    // Safety-valve fallback: serialize warm-up before `newRoom.connect(...)`
                    // (still off `@MainActor` inside `LiveKitAudioEngineAlwaysPreparedDriver`).
                    let prepareStartNs = mumboMonotonicNowNs()
                    let action = await lifecycle.prepareIfNeeded(
                        generation: expectedGeneration,
                        shouldEnableMic: shouldEnableMic,
                        config: effectiveConfig,
                        isWarmSwitch: false
                    )
                    warmPrepareAction = action
                    warmPrepareMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: prepareStartNs)
                    guard expectedGeneration == connectionGeneration, self.room === newRoom else {
                        _ = await audioEngineLifecycle.disableIfOwned(generation: expectedGeneration, reason: "superseded_after_prepare")
                        newRoom.remove(delegate: proxy)
                        await newRoom.disconnect()
                        return
                    }
                }
            }

            try await newRoom.registerRpcMethod(Self.channelSwitchRPCMethod) { [weak self, weak sourceRoom = newRoom] data in
                guard let self else {
                    return Self.rejectedAckJSON(requestID: data.requestId, errorCode: "transport_released", message: "Transport released")
                }
                return await self.handleIncomingChannelSwitchRPC(
                    payload: data.payload,
                    callerIdentity: data.callerIdentity.stringValue,
                    rpcRequestID: data.requestId,
                    sourceRoom: sourceRoom,
                    expectedGeneration: expectedGeneration
                )
            }
            // Register text/byte streams & custom RPC handlers BEFORE connect so early events never drop
            // and handler registration leaves the post-connect critical path.
            try await registerStructuredHandlers(on: newRoom)

            let roomConnectStartNs = mumboMonotonicNowNs()
            try await newRoom.connect(
                url: joinToken.url,
                token: joinToken.token,
                connectOptions: Self.makeConnectOptions(from: connectionOptions)
            )
            let connectMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: roomConnectStartNs)

            guard expectedGeneration == connectionGeneration, self.room === newRoom else {
                coldPrepareTask?.cancel()
                if let coldPrepareTask {
                    _ = await coldPrepareTask.value
                }
                _ = await audioEngineLifecycle.disableIfOwned(generation: expectedGeneration, reason: "superseded_after_room_connect")
                newRoom.remove(delegate: proxy)
                await Self.unregisterRoomHandlersOnly(
                    on: newRoom,
                    textTopics: MumboRealtimeTopics.defaultTextTopics,
                    byteTopics: MumboRealtimeTopics.defaultByteTopics,
                    rpcMethods: Array(pendingRPCHandlers.keys),
                    switchMethod: Self.channelSwitchRPCMethod
                )
                await newRoom.disconnect()
                return
            }

            // Enforce on-demand video subscription: auto-subscribe audio tracks concurrently (audio only).
            let audioSubscribeStartNs = mumboMonotonicNowNs()
            await subscribeExistingAudioTracks(in: newRoom)
            let audioSubscribeMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: audioSubscribeStartNs)

            let skippedRackAttach: Bool
            if isSameOriginWarmSwitch && LiveKitAudioRackBridge.shared.isAttached {
                skippedRackAttach = true
            } else {
                LiveKitAudioRackBridge.shared.attachProcessors()
                skippedRackAttach = false
            }
            syncInputGateState()
            let ncDecision = attachNoiseCancellationProcessorIfNeeded()
            let skippedNCAttach = (ncDecision == .keepExisting || ncDecision == .none)
            applyLocalServerModeration(from: newRoom.localParticipant.permissions)
            applyAllRemoteAudioPlayoutVolumes(in: newRoom)

            let reusedCaptureOptions = AudioEngineLifecycleCoordinator.shouldReuseCaptureOptions(
                isWarmSwitch: isSameOriginWarmSwitch,
                previousConfig: priorPublishedAudioConfig,
                nextConfig: effectiveConfig,
                previousPolicyCeilingBps: priorPolicyCeilingBps,
                nextPolicyCeilingBps: activePolicyCeilingBps
            )
            let captureOptionsToPass: AudioCaptureOptions? = reusedCaptureOptions
                ? nil
                : LiveKitAudioProfileMapper.makeCaptureOptions(from: effectiveConfig)

            // Mark room entered immediately (timeToEnterMs) while microphone capture/publish runs
            // in a generation-guarded background task.
            let timeToEnterMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: connectFlowStartNs)
            endReconnectBackgroundTask()
            mediaPlaneState = .connected
            connectionState = .connected(roomName: joinToken.roomName)
            setRecordingState(newRoom.isRecording)
            if effectiveE2EE.enabled {
                if let material = activeE2EEKeyMaterial, !material.isZeroized {
                    e2eeState = .active
                } else {
                    e2eeState = .keyMismatch
                }
                if effectiveE2EE.mode == .sframeRatchet {
                    startE2EEEpochRotationLoop(expectedGeneration: expectedGeneration)
                }
            } else {
                e2eeState = .disabled
            }
            sfuChannelMediaACL = Self.channelMediaACL(from: newRoom.localParticipant.permissions)
            routeChangeDebouncer.setBaseline(currentRouteFingerprint())
            hardwareMuteSync.setCallActive(true, effectiveMuted: isEffectiveInputMuted)
            startObservingRouteChanges()
            startObservingHardwareInputMuteChanges()
            syncAppMuteToHardware()
            startHealthWatchdog()
            startMeteringLoop()
            startQoSSamplingLoop()
            rebuildParticipants()

            let capturedWarmAction = warmPrepareAction
            let capturedWarmPrepareMs = warmPrepareMs
            let capturedColdPrepareTask = coldPrepareTask
            let capturedTextTopics = MumboRealtimeTopics.defaultTextTopics
            let capturedByteTopics = MumboRealtimeTopics.defaultByteTopics
            let capturedRPCMethods = Array(pendingRPCHandlers.keys)
            let capturedSwitchMethod = Self.channelSwitchRPCMethod
            let capturedRoom = newRoom
            let capturedProxy = proxy

            activeMicPublishTask = Task { @MainActor [weak self] in
                guard let self else {
                    capturedColdPrepareTask?.cancel()
                    return
                }
                defer {
                    if self.connectionGeneration == expectedGeneration {
                        self.activeMicPublishTask = nil
                    }
                }

                let resolvedAction: AudioEngineAlwaysPreparedAction
                let resolvedPrepareMs: Double
                if let capturedColdPrepareTask {
                    let result = await capturedColdPrepareTask.value
                    resolvedAction = result.action
                    resolvedPrepareMs = result.prepareMs
                } else {
                    resolvedAction = capturedWarmAction ?? .unchangedDisabled
                    resolvedPrepareMs = capturedWarmPrepareMs
                }

                guard !Task.isCancelled, expectedGeneration == self.connectionGeneration, self.room === capturedRoom else {
                    _ = await self.audioEngineLifecycle.disableIfOwned(
                        generation: expectedGeneration,
                        reason: "superseded_before_mic_publish"
                    )
                    capturedRoom.remove(delegate: capturedProxy)
                    await Self.unregisterRoomHandlersOnly(
                        on: capturedRoom,
                        textTopics: capturedTextTopics,
                        byteTopics: capturedByteTopics,
                        rpcMethods: capturedRPCMethods,
                        switchMethod: capturedSwitchMethod
                    )
                    await capturedRoom.disconnect()
                    return
                }

                let shouldEnableMicNow = self.shouldEnableMicrophoneCapture()
                if !shouldEnableMicNow && self.audioEngineLifecycle.isAlwaysPreparedEnabled {
                    _ = await self.audioEngineLifecycle.disable(
                        generation: expectedGeneration,
                        reason: "post_connect_mic_ineligible"
                    )
                    guard !Task.isCancelled, expectedGeneration == self.connectionGeneration, self.room === capturedRoom else {
                        return
                    }
                }

                let micPublishStartNs = mumboMonotonicNowNs()
                do {
                    // A warm capture can reuse its hardware configuration even
                    // when recent feedback requires a different encoding limit.
                    let options = self.microphonePublishOptions(from: self.audioProcessingConfig)
                    let useDefaults = reusedCaptureOptions && options == roomOptions.defaultAudioPublishOptions
                    try await capturedRoom.localParticipant.setMicrophone(
                        enabled: shouldEnableMicNow,
                        captureOptions: captureOptionsToPass,
                        publishOptions: useDefaults ? nil : options
                    )
                    let micPublishMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: micPublishStartNs)
                    let totalReadyMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: connectFlowStartNs)

                    guard !Task.isCancelled, expectedGeneration == self.connectionGeneration, self.room === capturedRoom else {
                        _ = await self.audioEngineLifecycle.disableIfOwned(
                            generation: expectedGeneration,
                            reason: "superseded_after_mic_publish"
                        )
                        capturedRoom.remove(delegate: capturedProxy)
                        await Self.unregisterRoomHandlersOnly(
                            on: capturedRoom,
                            textTopics: capturedTextTopics,
                            byteTopics: capturedByteTopics,
                            rpcMethods: capturedRPCMethods,
                            switchMethod: capturedSwitchMethod
                        )
                        await capturedRoom.disconnect()
                        return
                    }

                    self.lastPublishedAudioConfig = effectiveConfig
                    self.refreshAudioProcessingBackendStatus()
                    self.recordSwitchDiagnostics(
                        AudioEngineSwitchDiagnostics(
                            mode: isSameOriginWarmSwitch ? .warm : .cold,
                            alwaysPreparedAction: resolvedAction,
                            serverConnectMs: serverConnectMs,
                            tokenMintMs: tokenMintMs,
                            micPermissionMs: micPermissionMs,
                            prepareMs: resolvedPrepareMs,
                            connectMs: connectMs,
                            audioSubscribeMs: audioSubscribeMs,
                            micPublishMs: micPublishMs,
                            timeToEnterMs: timeToEnterMs,
                            totalMs: totalReadyMs,
                            serverTiming: serverTiming,
                            reusedCaptureOptions: reusedCaptureOptions,
                            skippedRackAttach: skippedRackAttach,
                            skippedNCAttach: skippedNCAttach
                        )
                    )
                    self.rebuildParticipants()
                } catch {
                    let micPublishMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: micPublishStartNs)
                    let totalReadyMs = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: connectFlowStartNs)
                    let isStillOwner = !Task.isCancelled && expectedGeneration == self.connectionGeneration && self.room === capturedRoom
                    _ = await self.audioEngineLifecycle.disableIfOwned(
                        generation: expectedGeneration,
                        reason: isStillOwner ? "mic_publish_error" : "superseded_mic_publish_error"
                    )
                    guard isStillOwner else {
                        return
                    }
                    let mappedError = Self.mapMicrophoneErrorIfNeeded(error)
                    let rawMessage = Self.mapClientError(mappedError).errorDescription ?? "Microphone could not be enabled."
                    let redactedMessage = ChannelSwitchTransition.sanitizeFailureMessage(rawMessage)
                    self.recordSwitchDiagnostics(
                        AudioEngineSwitchDiagnostics(
                            mode: isSameOriginWarmSwitch ? .warm : .cold,
                            alwaysPreparedAction: resolvedAction,
                            serverConnectMs: serverConnectMs,
                            tokenMintMs: tokenMintMs,
                            micPermissionMs: micPermissionMs,
                            prepareMs: resolvedPrepareMs,
                            connectMs: connectMs,
                            audioSubscribeMs: audioSubscribeMs,
                            micPublishMs: micPublishMs,
                            timeToEnterMs: timeToEnterMs,
                            totalMs: totalReadyMs,
                            serverTiming: serverTiming,
                            reusedCaptureOptions: reusedCaptureOptions,
                            skippedRackAttach: skippedRackAttach,
                            skippedNCAttach: skippedNCAttach
                        )
                    )
                    self.onAudioHealthWarning?(redactedMessage)
                    self.onStateChange?()
                }
            }
        } catch {
            // Generation isolation: never let a stale connection failure mutate `self` or wipe a newer room's state.
            coldPrepareTask?.cancel()
            if let coldPrepareTask {
                _ = await coldPrepareTask.value
            }
            let isCurrentRoom = (expectedGeneration == connectionGeneration && self.room === newRoom)
            if isCurrentRoom {
                await cleanupStructuredHandlers(on: newRoom)
                newRoom.remove(delegate: proxy)
                await newRoom.unregisterRpcMethod(Self.channelSwitchRPCMethod)
                await newRoom.disconnect()
            } else {
                newRoom.remove(delegate: proxy)
                await Self.unregisterRoomHandlersOnly(
                    on: newRoom,
                    textTopics: MumboRealtimeTopics.defaultTextTopics,
                    byteTopics: MumboRealtimeTopics.defaultByteTopics,
                    rpcMethods: Array(pendingRPCHandlers.keys),
                    switchMethod: Self.channelSwitchRPCMethod
                )
                await newRoom.disconnect()
                throw error
            }

            // Re-check generation after disconnect suspension in case a superseding switch started.
            guard expectedGeneration == connectionGeneration, self.room === newRoom else {
                throw error
            }

            _ = await audioEngineLifecycle.disable(generation: expectedGeneration, reason: "connect_error_rollback")
            guard expectedGeneration == connectionGeneration, self.room === newRoom else {
                throw error
            }

            detachNoiseCancellationProcessor()
            LiveKitAudioRackBridge.shared.detachProcessors()
            stopHealthWatchdog()
            stopObservingRouteChanges()
            stopObservingHardwareInputMuteChanges()
            hardwareMuteSync.setCallActive(false, effectiveMuted: isEffectiveInputMuted)
            audioSessionCoordinator.release(.activeCall)
            stopQoSSamplingLoop()
            stopMeteringLoop()
            stopObservingAudioDevices()
            resetAudioSubscriptionReconciliation()
            resetRemoteVolumeQueue()
            clearE2EEKeysSync(nextState: effectiveE2EE.enabled ? .error : .disabled)
            self.room = nil
            self.delegateProxy = nil
            self.audioRepublishCoordinator.reset()
            self.activePolicyCeilingBps = nil
            self.microphoneUplink = MicrophoneUplinkPolicy()
            self.baseChannelAudioProcessingConfig = .preset(.voice)
            self.audioProcessingBackendStatus = nil
            self.configuredChannelMediaACL = .audioOnly
            self.sfuChannelMediaACL = nil
            self.isScreenShareEnabled = false
            self.isCameraEnabled = false
            self.setRecordingState(false)
            self.screenShareCaptureBackend = nil
            self.remoteVideoTracks = []
            self.participants = []
            self.localAudioLevel = 0.0
            self.localInputMonitorLevel = 0.0
            self.localInputMonitorSmoother.reset()
            self.activeChannelID = ""
            self.activeRoomName = ""
            self.activeServerURL = ""
            let mappedError = Self.mapMicrophoneErrorIfNeeded(error)
            endReconnectBackgroundTask()
            lastDisconnectReason = Self.classifyDisconnectError(error)
            mediaPlaneState = .disconnected
            connectionState = .failed(Self.mapClientError(mappedError).errorDescription ?? mappedError.localizedDescription)
            throw mappedError
        }
    }

    public func disconnect() async {
        connectionGeneration &+= 1
        microphoneUplink = MicrophoneUplinkPolicy()
        let expectedGeneration = connectionGeneration
        audioEngineLifecycle.beginGeneration(expectedGeneration)
        activeMicPublishTask?.cancel()
        activeMicPublishTask = nil
        endReconnectBackgroundTask()
        switchTask?.cancel()
        switchTask = nil
        await stopLoopback()
        splitConnectRequestGeneration &+= 1
        await splitStreamManager.disconnect()
        activeVoiceStreamSplit = false
        activeVoiceStreamNodeID = nil
        activeVoiceLiveRoomName = nil
        lastPrewarmedOrigin = nil
        _ = await audioEngineLifecycle.disable(generation: expectedGeneration, reason: "disconnect")
        detachNoiseCancellationProcessor()
        LiveKitAudioRackBridge.shared.detachProcessors()
        stopHealthWatchdog()
        stopObservingRouteChanges()
        stopObservingHardwareInputMuteChanges()
        hardwareMuteSync.setCallActive(false, effectiveMuted: isEffectiveInputMuted)
        LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(true)
        audioSessionCoordinator.release(.activeCall)
        stopQoSSamplingLoop()
        stopMeteringLoop()
        stopObservingAudioDevices()
        resetAudioSubscriptionReconciliation()
        resetRemoteVolumeQueue()

        let existingRoom = room
        let existingProxy = delegateProxy

        // Zeroize in-memory keys and room E2EE synchronously before the first suspension point
        // so a concurrent connect() can never be wiped by a resuming disconnect().
        clearE2EEKeysSync(nextState: .disabled)

        room = nil
        delegateProxy = nil
        audioRepublishCoordinator.reset()
        activePolicyCeilingBps = nil
        baseChannelAudioProcessingConfig = .preset(.voice)
        audioProcessingBackendStatus = nil
        configuredChannelMediaACL = .audioOnly
        sfuChannelMediaACL = nil
        isServerMuted = false
        isServerDeafened = false
        isPTTActive = false
        isScreenShareEnabled = false
        isCameraEnabled = false
        setRecordingState(false)
        #if os(macOS)
        if #available(macOS 13.0, *),
           let controller = screenShareCaptureControllerStorage as? ScreenShareCaptureController {
            await controller.stopCapture(in: existingRoom)
            screenShareCaptureControllerStorage = nil
        }
        #endif
        screenShareCaptureBackend = nil
        remoteVideoTracks = []
        remoteStreamAudioVolumes.removeAll()
        remoteStreamAudioMutedIDs.removeAll()
        videoQoSSnapshotsByTrackID.removeAll()
        activeChannelID = ""
        activeRoomName = ""
        activeServerURL = ""
        participants = []
        localAudioLevel = 0.0
        localInputMonitorLevel = 0.0
        localInputMonitorSmoother.reset()
        isServerMuted = false
        isServerDeafened = false
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()

        if let existingRoom {
            await cleanupStructuredHandlers(on: existingRoom)
            if let existingProxy {
                existingRoom.remove(delegate: existingProxy)
            }
            await existingRoom.unregisterRpcMethod(Self.channelSwitchRPCMethod)
            await existingRoom.disconnect()
        }

        if expectedGeneration == connectionGeneration {
            lastDisconnectReason = .userInitiated
            mediaPlaneState = .disconnected
            connectionState = .disconnected
            onMediaStateChange?()
        }
    }

    // MARK: - Application-Layer SFrame E2EE

    public func configureE2EE(_ configuration: MumboE2EEConfiguration, initialKey: MumboE2EEKeyMaterial?) async throws {
        let normalized = configuration.normalized()
        guard normalized.enabled else {
            clearE2EEKeysSync(nextState: .disabled)
            return
        }
        // Fail closed: LiveKit's Room.setE2EEEnabled(true) is a silent no-op if the active Room
        // was constructed without EncryptionOptions. Never report .active on a plaintext room.
        if room != nil, case .connected = connectionState, e2eeKeyProvider == nil {
            e2eeState = .disabled
            throw MumboE2EEError.configurationMismatch(
                "Cannot enable E2EE on an active plaintext room; reconnect with E2EE enabled"
            )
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

            if let provider = e2eeKeyProvider {
                let participantID = normalized.sharedKeyMode ? nil : room?.localParticipant.identity?.stringValue
                applyKeyMaterial(initialKey, to: provider, config: normalized, participantID: participantID)
                e2eeKeyIndex = provider.getCurrentKeyIndex()
            }
        }
        e2eeConfiguration = normalized
        if let room, case .connected = connectionState {
            hasStagedE2EEKey = false
            if let material = activeE2EEKeyMaterial, !material.isZeroized {
                if e2eeEpochController.localPublicKeyData == nil {
                    e2eeEpochController.startSession(
                        roomName: activeRoomName,
                        localIdentity: room.localParticipant.identity?.stringValue ?? lastIdentity,
                        configuration: normalized,
                        initialKey: material
                    )
                } else {
                    e2eeEpochController.syncKeyMaterial(material, reason: .initial)
                }
            }
            syncE2EEEpochMetadata()
            let hasKey = activeE2EEKeyMaterial.map { !$0.isZeroized } ?? false
            room.setE2EEEnabled(true)
            e2eeState = hasKey ? .active : .keyMismatch
            if normalized.mode == .sframeRatchet {
                startE2EEEpochRotationLoop(expectedGeneration: connectionGeneration)
            } else {
                stopE2EEEpochRotationLoop()
            }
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

        let nextMaterial: MumboE2EEKeyMaterial
        if let existing = activeE2EEKeyMaterial {
            let result = try existing.replaceKey(with: bytes, keyIndex: targetIndex, expectedMinimumLength: requiredBytes)
            e2eeKeyIndex = result.keyIndex
            e2eeEpoch = result.epoch
            nextMaterial = existing
        } else {
            let nextEpoch = e2eeEpoch &+ 1
            nextMaterial = try MumboE2EEKeyMaterial(
                keyBytes: bytes,
                keyIndex: targetIndex,
                epoch: nextEpoch,
                mode: config.mode,
                keyRingSize: config.keyRingSize
            )
            activeE2EEKeyMaterial = nextMaterial
            e2eeKeyIndex = targetIndex
            e2eeEpoch = nextEpoch
        }

        let localIdentity = room?.localParticipant.identity?.stringValue ?? (lastIdentity.isEmpty ? nil : lastIdentity)
        if let provider = e2eeKeyProvider {
            let participantID = config.sharedKeyMode ? nil : localIdentity
            applyKeyMaterial(nextMaterial, to: provider, config: config, participantID: participantID)
            e2eeKeyIndex = provider.getCurrentKeyIndex()
        }
        e2eeEpochController.syncKeyMaterial(nextMaterial, reason: .manual)
        syncE2EEEpochMetadata()

        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            epochID: e2eeEpochID,
            mode: config.mode,
            reason: .manual,
            participantIdentity: localIdentity,
            forwardSecrecyFingerprint: e2eeForwardSecrecyFingerprint
        )
        onE2EEKeyRotation?(event)
        return event
    }

    @discardableResult
    public func ratchetE2EEKey(participantIdentity: String? = nil, keyIndex: Int32? = nil) async throws -> MumboE2EEKeyRotationEvent {
        let config = e2eeConfiguration.normalized()
        guard config.enabled else {
            throw MumboE2EEError.notEnabled
        }
        let targetIndex = MumboE2EEKeyMaterial.normalizedIndex(keyIndex ?? e2eeKeyIndex, ringSize: config.keyRingSize)
        let localIdentity = room?.localParticipant.identity?.stringValue ?? (lastIdentity.isEmpty ? nil : lastIdentity)
        let effectiveParticipantID = participantIdentity ?? (config.sharedKeyMode ? nil : localIdentity)

        if let provider = e2eeKeyProvider {
            if !config.sharedKeyMode, effectiveParticipantID == nil {
                throw MumboE2EEError.configurationMismatch("participantIdentity required for non-shared-key ratchet")
            }
            guard var ratcheted = provider.ratchetKey(participantId: effectiveParticipantID, index: targetIndex),
                  !ratcheted.isEmpty else {
                throw MumboE2EEError.keyRotationFailed("LiveKit key provider returned nil")
            }
            defer { MumboE2EEKeyMaterial.secureZero(&ratcheted) }
            if let existing = activeE2EEKeyMaterial, !existing.isZeroized {
                let result = try existing.replaceKey(
                    with: [UInt8](ratcheted),
                    keyIndex: targetIndex,
                    expectedMinimumLength: min(MumboE2EEKeyMaterial.minimumKeyByteCount, ratcheted.count)
                )
                e2eeKeyIndex = result.keyIndex
                e2eeEpoch = result.epoch
                e2eeEpochController.syncKeyMaterial(existing, reason: .manual)
            } else {
                e2eeKeyIndex = targetIndex
                e2eeEpoch &+= 1
            }
            if let effectiveParticipantID {
                e2eeParticipantIDsWithKeys.insert(effectiveParticipantID)
            }
        } else if let material = activeE2EEKeyMaterial, !material.isZeroized {
            e2eeEpoch = try material.ratchetForward(salt: Data(config.ratchetSalt.utf8))
            e2eeKeyIndex = targetIndex
            e2eeEpochController.syncKeyMaterial(material, reason: .manual)
        } else {
            throw MumboE2EEError.missingKeyMaterial
        }
        syncE2EEEpochMetadata()

        if case .connected = connectionState {
            e2eeState = .active
        }
        let event = MumboE2EEKeyRotationEvent(
            keyIndex: e2eeKeyIndex,
            epoch: e2eeEpoch,
            epochID: e2eeEpochID,
            mode: config.mode,
            reason: .manual,
            participantIdentity: effectiveParticipantID,
            forwardSecrecyFingerprint: e2eeForwardSecrecyFingerprint
        )
        onE2EEKeyRotation?(event)
        return event
    }

    @discardableResult
    public func recoverE2EEKeyMismatch() async throws -> MumboE2EEKeyRotationEvent {
        let config = e2eeConfiguration.normalized()
        guard config.enabled else {
            throw MumboE2EEError.notEnabled
        }
        if e2eeEpochController.localPublicKeyData == nil {
            e2eeEpochController.startSession(
                roomName: activeRoomName,
                localIdentity: room?.localParticipant.identity?.stringValue ?? lastIdentity,
                configuration: config,
                initialKey: activeE2EEKeyMaterial
            )
        }
        let transition = try e2eeEpochController.recoverFromKeyMismatch()
        installEpochTransition(transition, config: config)
        await dispatchE2EEEnvelopes(transition.envelopes)
        return transition.event
    }

    public func clearE2EEKeys() async {
        clearE2EEKeysSync(nextState: .disabled)
    }

    private func clearE2EEKeysSync(nextState: MumboE2EEState = .disabled) {
        stopE2EEEpochRotationLoop()
        e2eeEpochController.reset()
        if let provider = e2eeKeyProvider {
            Self.zeroizeProvider(provider, participantIDs: e2eeParticipantIDsWithKeys)
        }
        e2eeParticipantIDsWithKeys.removeAll()
        e2eeKeyProvider = nil
        activeE2EEKeyMaterial?.zeroize()
        activeE2EEKeyMaterial = nil
        hasStagedE2EEKey = false
        room?.setE2EEEnabled(false)
        e2eeConfiguration = .disabled
        e2eeKeyIndex = 0
        e2eeEpoch = 0
        e2eeEpochID = nil
        e2eeForwardSecrecyFingerprint = nil
        e2eePeerCount = 0
        e2eeLastRotationReason = nil
        e2eeState = nextState
    }

    private func syncE2EEEpochMetadata() {
        e2eeEpochID = e2eeEpochController.epochID
        e2eeForwardSecrecyFingerprint = e2eeEpochController.forwardSecrecyFingerprint
        e2eePeerCount = e2eeEpochController.peerCount
        e2eeLastRotationReason = e2eeEpochController.lastRotationReason
    }

    private func installEpochTransition(_ transition: MumboE2EEEpochTransition, config: MumboE2EEConfiguration) {
        activeE2EEKeyMaterial = transition.keyMaterial
        let localIdentity = room?.localParticipant.identity?.stringValue ?? (lastIdentity.isEmpty ? nil : lastIdentity)
        if let provider = e2eeKeyProvider {
            let participantID = config.sharedKeyMode ? nil : localIdentity
            applyKeyMaterial(transition.keyMaterial, to: provider, config: config, participantID: participantID)
            e2eeKeyIndex = provider.getCurrentKeyIndex()
        } else {
            e2eeKeyIndex = transition.event.keyIndex
        }
        e2eeEpoch = transition.event.epoch
        syncE2EEEpochMetadata()
        if case .connected = connectionState {
            room?.setE2EEEnabled(true)
            e2eeState = .active
        }
        onE2EEKeyRotation?(transition.event)
    }

    private func startE2EEEpochRotationLoop(expectedGeneration: UInt64) {
        stopE2EEEpochRotationLoop()
        let ttl = e2eeConfiguration.epochTTLSeconds
        let pollSeconds = max(5.0, min(30.0, ttl / 4.0))
        e2eeEpochRotationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pollSeconds))
                guard !Task.isCancelled, let self else { break }
                guard self.connectionGeneration == expectedGeneration,
                      case .connected = self.connectionState,
                      self.e2eeConfiguration.enabled,
                      self.e2eeConfiguration.mode == .sframeRatchet else {
                    break
                }
                if let transition = try? self.e2eeEpochController.rotateIfTTLExpired() {
                    self.installEpochTransition(transition, config: self.e2eeConfiguration)
                    await self.dispatchE2EEEnvelopes(transition.envelopes)
                }
            }
        }
    }

    private func stopE2EEEpochRotationLoop() {
        e2eeEpochRotationTask?.cancel()
        e2eeEpochRotationTask = nil
    }

    private func dispatchE2EEEnvelopes(_ envelopes: [E2EEKeyEnvelope]) async {
        guard let room, case .connected = connectionState else { return }
        for envelope in envelopes {
            guard let recipient = envelope.recipientIdentity, !recipient.isEmpty else { continue }
            guard let payload = try? MumboE2EEEnvelopeWireCodec.encode(envelope, encoder: encoder) else { continue }
            _ = try? await room.localParticipant.performRpc(
                destinationIdentity: Participant.Identity(from: recipient),
                method: MumboRealtimeTopics.rpcE2EEKeyExchange,
                payload: payload,
                responseTimeout: MumboStreamLimits.defaultRPCTimeoutSeconds,
                maxRoundTripLatency: MumboStreamLimits.defaultRPCMaxRoundTripLatencySeconds
            )
        }
    }

    private func announceLocalE2EEPublicKey(to recipientIdentity: String) async {
        guard let room,
              case .connected = connectionState,
              e2eeConfiguration.enabled,
              e2eeConfiguration.mode == .sframeRatchet,
              let pubKeyB64 = e2eeEpochController.localPublicKeyB64 else {
            return
        }
        let localID = room.localParticipant.identity?.stringValue ?? lastIdentity
        guard !localID.isEmpty, recipientIdentity != localID else { return }
        let announcement = MumboE2EEPublicKeyAnnouncement(
            participantIdentity: localID,
            publicKeyB64: pubKeyB64,
            epoch: e2eeEpoch
        )
        guard let payload = try? announcement.encodedPayload(encoder: encoder) else { return }
        _ = try? await room.localParticipant.performRpc(
            destinationIdentity: Participant.Identity(from: recipientIdentity),
            method: MumboRealtimeTopics.rpcE2EEPublicKey,
            payload: payload,
            responseTimeout: MumboStreamLimits.defaultRPCTimeoutSeconds,
            maxRoundTripLatency: MumboStreamLimits.defaultRPCMaxRoundTripLatencySeconds
        )
    }

    private func handleIncomingE2EEPublicKeyRPC(
        payload: String,
        callerIdentity: String,
        sourceRoom: Room?
    ) async -> String {
        guard let room, let sourceRoom, sourceRoom === room,
              e2eeConfiguration.enabled,
              e2eeConfiguration.mode == .sframeRatchet else {
            return "{\"accepted\":false}"
        }
        let localID = room.localParticipant.identity?.stringValue ?? lastIdentity
        switch MumboE2EEPublicKeyAnnouncement.decodeRemote(
            payload: payload,
            callerIdentity: callerIdentity,
            localIdentity: localID,
            decoder: decoder
        ) {
        case .failure:
            return "{\"accepted\":false}"
        case let .success(announcement):
            guard let pubData = Data(base64Encoded: announcement.publicKeyB64) else {
                return "{\"accepted\":false}"
            }
            if activeE2EEKeyMaterial != nil {
                if let transition = try? e2eeEpochController.handleParticipantJoined(
                    announcement.participantIdentity,
                    publicKeyData: pubData
                ) {
                    installEpochTransition(transition, config: e2eeConfiguration)
                    await dispatchE2EEEnvelopes(transition.envelopes)
                }
            } else {
                try? e2eeEpochController.registerPeerPublicKey(
                    pubData,
                    participantIdentity: announcement.participantIdentity
                )
                syncE2EEEpochMetadata()
            }
            return "{\"accepted\":true}"
        }
    }

    private func handleIncomingE2EEKeyExchangeRPC(
        payload: String,
        callerIdentity: String,
        sourceRoom: Room?
    ) async -> String {
        guard let room, let sourceRoom, sourceRoom === room,
              e2eeConfiguration.enabled else {
            return "{\"accepted\":false}"
        }
        let localID = room.localParticipant.identity?.stringValue ?? lastIdentity
        switch MumboE2EEEnvelopeWireCodec.decodeRemote(
            payload: payload,
            callerIdentity: callerIdentity,
            localIdentity: localID,
            decoder: decoder
        ) {
        case .failure:
            return "{\"accepted\":false}"
        case let .success(envelope):
            do {
                let transition = try e2eeEpochController.applyIncomingEnvelope(
                    envelope,
                    verifiedSenderIdentity: callerIdentity,
                    allowRecovery: e2eeState == .keyMismatch
                )
                installEpochTransition(transition, config: e2eeConfiguration)
                return "{\"accepted\":true}"
            } catch {
                e2eeState = .keyMismatch
                onE2EEDecryptionFailure?(
                    MumboE2EEDecryptionFailureEvent(
                        participantIdentity: callerIdentity,
                        trackSID: nil,
                        source: .dataChannel,
                        reason: "envelope_open_failed"
                    )
                )
                return "{\"accepted\":false}"
            }
        }
    }

    fileprivate func handleRemoteParticipantConnected(
        participantIdentity: String,
        sourceRoom: Room?
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        if isActiveMixerParticipant(participantIdentity) {
            reconcileAudioSubscriptions(in: room)
            return
        }
        rebuildParticipants()
        onDownlinkAudioMixEvent?(.remoteParticipantJoined(identity: participantIdentity))
        guard e2eeConfiguration.enabled, e2eeConfiguration.mode == .sframeRatchet else { return }
        let expectedGeneration = connectionGeneration
        Task { [weak self] in
            guard let self, self.connectionGeneration == expectedGeneration else { return }
            await self.announceLocalE2EEPublicKey(to: participantIdentity)
            guard self.connectionGeneration == expectedGeneration,
                  let material = self.activeE2EEKeyMaterial, !material.isZeroized else {
                return
            }
            if let transition = try? self.e2eeEpochController.handleParticipantJoined(participantIdentity) {
                self.installEpochTransition(transition, config: self.e2eeConfiguration)
                await self.dispatchE2EEEnvelopes(transition.envelopes)
            }
        }
    }

    fileprivate func handleRemoteParticipantDisconnected(
        participantIdentity: String,
        sourceRoom: Room?
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        if isActiveMixerParticipant(participantIdentity) {
            onDownlinkAudioMixEvent?(.mixerParticipantLeft(identity: participantIdentity))
            return
        }
        rebuildParticipants()
        onDownlinkAudioMixEvent?(.remoteParticipantLeft(identity: participantIdentity))
        guard e2eeConfiguration.enabled,
              e2eeConfiguration.mode == .sframeRatchet,
              let material = activeE2EEKeyMaterial,
              !material.isZeroized else {
            return
        }
        let expectedGeneration = connectionGeneration
        Task { [weak self] in
            guard let self, self.connectionGeneration == expectedGeneration else { return }
            if let transition = try? self.e2eeEpochController.handleParticipantLeft(participantIdentity) {
                self.installEpochTransition(transition, config: self.e2eeConfiguration)
                await self.dispatchE2EEEnvelopes(transition.envelopes)
            }
        }
    }

    private static func zeroizeProvider(_ provider: BaseKeyProvider, participantIDs: Set<String>) {
        let options = provider.options
        let ringSize = max(1, options.keyRingSize)
        let keyByteCount = max(1, Int(options.keySize.rawValue / 8))
        var zeroBytes = Data(count: keyByteCount)
        defer { MumboE2EEKeyMaterial.secureZero(&zeroBytes) }
        if options.sharedKey {
            for index in 0..<ringSize {
                provider.setKey(keyData: zeroBytes, index: index)
            }
        } else {
            for participantID in participantIDs {
                for index in 0..<ringSize {
                    provider.setKey(keyData: zeroBytes, participantId: participantID, index: index)
                }
            }
        }
        provider.setCurrentKeyIndex(0)
    }

    private func resolveE2EEConfiguration(for joinToken: JoinTokenResponse) -> MumboE2EEConfiguration {
        if joinToken.isE2EEEnabled {
            return e2eeConfiguration.enabled
                ? e2eeConfiguration.normalized()
                : MumboE2EEConfiguration.forMode(joinToken.effectiveE2EEMode)
        }
        if e2eeConfiguration.enabled, joinToken.e2eeEnabled != false {
            return e2eeConfiguration.normalized()
        }
        return .disabled
    }

    private func applyKeyMaterial(
        _ material: MumboE2EEKeyMaterial,
        to provider: BaseKeyProvider,
        config: MumboE2EEConfiguration,
        participantID: String?
    ) {
        guard var keyData = material.copyKeyData() else { return }
        defer { MumboE2EEKeyMaterial.secureZero(&keyData) }
        let targetIndex = MumboE2EEKeyMaterial.normalizedIndex(material.keyIndex, ringSize: config.keyRingSize)
        if config.sharedKeyMode {
            provider.setKey(keyData: keyData, index: targetIndex)
        } else if let participantID, !participantID.isEmpty {
            provider.setKey(keyData: keyData, participantId: participantID, index: targetIndex)
            provider.setCurrentKeyIndex(targetIndex)
            e2eeParticipantIDsWithKeys.insert(participantID)
        }
    }

    private static func makeKeyProviderOptions(from config: MumboE2EEConfiguration) -> KeyProviderOptions {
        let kdf: KeyDerivationAlgorithm = (config.keyDerivationAlgorithm == .hkdf) ? .hkdf : .pbkdf2
        let keySize: KeySize = (config.keySize == .bits128) ? .bits128 : .bits256
        return KeyProviderOptions(
            sharedKey: config.sharedKeyMode,
            ratchetSalt: Data(config.ratchetSalt.utf8),
            ratchetWindowSize: config.ratchetWindowSize,
            failureTolerance: config.failureTolerance,
            keyRingSize: config.keyRingSize,
            discardFrameWhenCryptorNotReady: config.discardFrameWhenCryptorNotReady,
            keyDerivationAlgorithm: kdf,
            keySize: keySize
        )
    }

    public func setMuted(_ muted: Bool) async throws {
        if room != nil, case .connected = connectionState, !muted && !isDeafened && !isServerMuted && !isServerDeafened {
            let authGeneration = connectionGeneration
            try await ensureMicrophoneAuthorization(requestIfNeeded: true)
            guard authGeneration == connectionGeneration,
                  room != nil,
                  case .connected = connectionState else {
                return
            }
        }

        // Re-read state after any authorization suspension so concurrent
        // setDeafened(true), setMuted(true), moderation, or disconnect() cannot be clobbered.
        let previousMuted = isMuted
        let previousAudioLevel = localAudioLevel
        let effectiveMuted = (isDeafened || isServerMuted || isServerDeafened) ? true : muted
        let willEnableMic = !effectiveMuted && !isDeafened && !isServerMuted && !isServerDeafened

        isMuted = effectiveMuted
        bluetoothMuteLock.userExplicitlySetMute(effectiveMuted)
        if effectiveMuted {
            localAudioLevel = 0.0
            localLevelSmoother.reset()
        }
        let wasIdleHardwareMuted = isIdleHardwareMuted
        if !effectiveMuted {
            isIdleHardwareMuted = false
        }
        LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(effectiveMuted)
        if let room, case .connected = connectionState {
            let shouldUpdateHardware = !isChannelUplinkPaused && loopbackMode != .server && (
                !inStreamAudioGatingEnabled
                || hardwareMutePolicy.muteHardwareOnExplicitMute
                || (wasIdleHardwareMuted && !effectiveMuted)
            )
            if shouldUpdateHardware {
                let opGeneration = connectionGeneration
                do {
                    try await room.localParticipant.setMicrophone(
                        enabled: willEnableMic,
                        captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                        publishOptions: microphonePublishOptions(from: audioProcessingConfig)
                    )
                    guard opGeneration == connectionGeneration else { return }
                    if willEnableMic {
                        LiveKitAudioRackBridge.shared.healthTracker.recordInputCallback()
                    }
                    lastPublishedAudioConfig = audioProcessingConfig
                } catch {
                    guard opGeneration == connectionGeneration else {
                        throw Self.mapMicrophoneErrorIfNeeded(error)
                    }
                    let rollbackMuted = (isDeafened || isServerMuted || isServerDeafened) ? true : previousMuted
                    isMuted = rollbackMuted
                    isIdleHardwareMuted = wasIdleHardwareMuted
                    bluetoothMuteLock.userExplicitlySetMute(rollbackMuted)
                    LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(rollbackMuted)
                    localAudioLevel = (isDeafened || rollbackMuted || isServerMuted || isServerDeafened) ? 0.0 : previousAudioLevel
                    syncAppMuteToHardware()
                    rebuildParticipants()
                    throw Self.mapMicrophoneErrorIfNeeded(error)
                }
            }
        }
        syncAppMuteToHardware()
        rebuildParticipants()
    }

    public func setDeafened(_ deafened: Bool) async throws {
        if room != nil, case .connected = connectionState, !deafened && !isMuted && !isServerDeafened && !isServerMuted {
            let authGeneration = connectionGeneration
            try await ensureMicrophoneAuthorization(requestIfNeeded: true)
            guard authGeneration == connectionGeneration,
                  room != nil,
                  case .connected = connectionState else {
                return
            }
        }

        // Re-read state after any authorization suspension so concurrent
        // mute/deafen/moderation/disconnect transitions preserve invariants.
        let previousDeafened = isDeafened
        let previousMuted = isMuted
        let previousAudioLevel = localAudioLevel
        let effectiveDeafened = isServerDeafened ? true : deafened
        let nextMuted = (effectiveDeafened || isServerMuted) ? true : isMuted
        let willEnableMic = !nextMuted && !effectiveDeafened && !isServerMuted && !isServerDeafened

        isDeafened = effectiveDeafened
        let wasIdleHardwareMuted = isIdleHardwareMuted
        if effectiveDeafened || isServerMuted {
            isMuted = true
            isIdleHardwareMuted = false
            localAudioLevel = 0.0
            localLevelSmoother.reset()
        } else if !isMuted {
            isIdleHardwareMuted = false
        }
        setLoopbackOutputMuted(effectiveDeafened)
        bluetoothMuteLock.userExplicitlySetMute(isMuted)
        LiveKitAudioRackBridge.shared.inputGate.setDeafened(effectiveDeafened)
        if !effectiveDeafened {
            LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(isMuted)
        }
        if let room {
            updateDuckingAndPlayoutVolumes(in: room)
            if case .connected = connectionState, !isChannelUplinkPaused && loopbackMode != .server {
                let shouldEnableMic = inStreamAudioGatingEnabled
                    ? (!effectiveDeafened && !isServerMuted && !isServerDeafened && !isIdleHardwareMuted)
                    : willEnableMic
                let opGeneration = connectionGeneration
                do {
                    try await room.localParticipant.setMicrophone(
                        enabled: shouldEnableMic,
                        captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                        publishOptions: microphonePublishOptions(from: audioProcessingConfig)
                    )
                    guard opGeneration == connectionGeneration else { return }
                    if shouldEnableMic {
                        LiveKitAudioRackBridge.shared.healthTracker.recordInputCallback()
                    }
                    lastPublishedAudioConfig = audioProcessingConfig
                } catch {
                    guard opGeneration == connectionGeneration else {
                        throw Self.mapMicrophoneErrorIfNeeded(error)
                    }
                    let rollbackDeafened = isServerDeafened ? true : previousDeafened
                    let rollbackMuted = (rollbackDeafened || isServerMuted) ? true : previousMuted
                    isDeafened = rollbackDeafened
                    isMuted = rollbackMuted
                    isIdleHardwareMuted = wasIdleHardwareMuted
                    bluetoothMuteLock.userExplicitlySetMute(rollbackMuted)
                    LiveKitAudioRackBridge.shared.inputGate.setDeafened(rollbackDeafened)
                    if !rollbackDeafened {
                        LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(rollbackMuted)
                    }
                    localAudioLevel = (rollbackDeafened || rollbackMuted || isServerMuted || isServerDeafened) ? 0.0 : previousAudioLevel
                    applyAllRemoteAudioPlayoutVolumes(in: room)
                    syncAppMuteToHardware()
                    rebuildParticipants()
                    throw Self.mapMicrophoneErrorIfNeeded(error)
                }
            }
        }
        syncAppMuteToHardware()
        rebuildParticipants()
    }

    /// Zero-glitch hot-mic PTT gate toggle: never calls `setMicrophone(enabled:)` so
    /// the WebRTC capture track remains warm with zero first-syllable clipping.
    public func setPushToTalkActive(_ active: Bool) async {
        guard currentTransmitMode == .ptt else { return }
        if active && (isDeafened || isServerMuted || isServerDeafened) { return }
        let nextActive = active && !isDeafened && !isServerMuted && !isServerDeafened
        let nextMuted = !nextActive
        isPTTActive = nextActive
        isMuted = nextMuted
        bluetoothMuteLock.userExplicitlySetMute(nextMuted)
        if nextMuted {
            localAudioLevel = 0.0
            localLevelSmoother.reset()
        }
        let gate = LiveKitAudioRackBridge.shared.inputGate
        gate.setSelfMuted(nextMuted)
        gate.setPTTActive(nextActive)
        let shouldWakeIdleMic = nextActive && isIdleHardwareMuted
        if shouldWakeIdleMic {
            isIdleHardwareMuted = false
        }
        if (!inStreamAudioGatingEnabled || shouldWakeIdleMic),
           !isChannelUplinkPaused,
           loopbackMode != .server,
           let room,
           case .connected = connectionState {
            let enable = nextActive
            _ = try? await room.localParticipant.setMicrophone(
                enabled: enable,
                captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                publishOptions: microphonePublishOptions(from: audioProcessingConfig)
            )
            if enable {
                LiveKitAudioRackBridge.shared.healthTracker.recordInputCallback()
            }
            lastPublishedAudioConfig = audioProcessingConfig
        }
        syncAppMuteToHardware()
        rebuildParticipants()
    }

    public func setTransmitMode(_ mode: MumboTransmitMode) {
        let previous = currentTransmitMode
        currentTransmitMode = mode
        let gate = LiveKitAudioRackBridge.shared.inputGate
        if mode == .ptt {
            isPTTActive = false
            localAudioLevel = 0.0
            localLevelSmoother.reset()
            gate.setPTTActive(false)
            if previous != .ptt {
                isMuted = true
                bluetoothMuteLock.userExplicitlySetMute(true)
            }
            gate.setSelfMuted(true)
        } else {
            isPTTActive = false
        }
        gate.setMode(
            MumboInStreamTransmitMode(transmitMode: mode),
            blankingSeconds: hardwareMutePolicy.modeSwitchBlankingSeconds
        )
        if mode == .ptt && previous != .ptt {
            rebuildParticipants()
        }
    }

    public func setVADConfiguration(_ configuration: MumboVADConfiguration) {
        LiveKitAudioRackBridge.shared.inputGate.updateVADConfiguration(configuration)
    }

    public func setInputMicGain(_ gain: Float) {
        LiveKitAudioRackBridge.shared.inputGate.setInputGain(gain)
    }

    public func setPostVADAGCEnabled(_ enabled: Bool) {
        preferredPostVADAGCEnabled = enabled
        syncPostVADAGCState()
    }

    private func syncPostVADAGCState() {
        let effective = preferredPostVADAGCEnabled
            && userAudioQualityPreferences?.hiResAudioEnabled != true
            && audioProcessingConfig.profile != .musicHiFi
        LiveKitAudioRackBridge.shared.inputGate.setPostVADAGCEnabled(effective)
    }

    /// Filters system-initiated mute callbacks through the `1.5s` Bluetooth route-change lock.
    /// Returns `true` if accepted, or `false` if rejected to preserve the user's mute intent.
    @discardableResult
    public func handleSystemMuteStateUpdate(_ systemMuted: Bool) -> Bool {
        bluetoothMuteLock.shouldAcceptSystemMuteCallback(
            systemMuted: systemMuted,
            nowUptimeNs: mumboMonotonicNowNs()
        )
    }

    private func syncInputGateState() {
        let gate = LiveKitAudioRackBridge.shared.inputGate
        isPTTActive = false
        gate.setMode(
            MumboInStreamTransmitMode(transmitMode: currentTransmitMode),
            blankingSeconds: hardwareMutePolicy.modeSwitchBlankingSeconds
        )
        gate.setDeafened(isDeafened)
        if !isDeafened {
            gate.setSelfMuted(isMuted || currentTransmitMode == .ptt)
        }
        gate.setPTTActive(false)
    }

    // MARK: - 5s Bidirectional Callback Health Watchdog & iOS Route-Change Lock

    private var isInputCaptureExpected: Bool {
        if isDeafened || isIdleHardwareMuted {
            return false
        }
        if !inStreamAudioGatingEnabled || hardwareMutePolicy.muteHardwareOnExplicitMute {
            return !isMuted
        }
        return true
    }

    private func startHealthWatchdog() {
        stopHealthWatchdog()
        guard !LiveKitAudioRackBridge.shared.isSafeModeEnabled else { return }
        LiveKitAudioRackBridge.shared.healthTracker.beginMonitoring()
        healthWatchdog.setActiveCall(true)

        healthWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      let activeRoom = self.room,
                      case .connected = self.connectionState
                else {
                    break
                }
                #if os(iOS)
                guard self.callAudioSession.isAudioRunning else {
                    // Waiting for CallKit, on hold or interrupted: silent callbacks are not a stall.
                    LiveKitAudioRackBridge.shared.healthTracker.beginMonitoring()
                    continue
                }
                #endif
                let now = mumboMonotonicNowNs()
                let snapshot = LiveKitAudioRackBridge.shared.healthTracker.snapshot()
                let monitorInput = self.isInputCaptureExpected
                let decision = self.healthWatchdog.evaluate(
                    snapshot: snapshot,
                    nowUptimeNs: now,
                    monitorInput: monitorInput
                )
                if case let .triggerRecovery(directions, attempt, _, notifyUser) = decision {
                    if notifyUser {
                        let dirList = directions.map(\.rawValue).sorted().joined(separator: ", ")
                        self.onAudioHealthWarning?(
                            "Audio callback stalled (\(dirList)). Attempting recovery #\(attempt)…"
                        )
                    }
                    await self.attemptAudioRecovery(in: activeRoom, directions: directions)
                }

                // Optional prolonged-silence hardware mute fallback (disabled when nil).
                // Once engaged, `isIdleHardwareMuted` suppresses both repeat disable calls
                // and watchdog input-stall restarts so no toggle oscillation can occur.
                if self.inStreamAudioGatingEnabled,
                   !self.isDeafened,
                   !self.isIdleHardwareMuted,
                   !self.isChannelUplinkPaused,
                   self.loopbackMode != .server,
                   LiveKitAudioRackBridge.shared.inputGate.shouldHardwareMuteForProlongedSilence(
                       policy: self.hardwareMutePolicy,
                       nowUptimeNs: now
                   ),
                   activeRoom.localParticipant.isMicrophoneEnabled()
                {
                    self.isIdleHardwareMuted = true
                    _ = try? await activeRoom.localParticipant.setMicrophone(enabled: false)
                }
            }
        }
    }

    private func stopHealthWatchdog() {
        healthWatchdogTask?.cancel()
        healthWatchdogTask = nil
        healthWatchdog.setActiveCall(false)
        isIdleHardwareMuted = false
        LiveKitAudioRackBridge.shared.healthTracker.stopMonitoring()
    }

    private func attemptAudioRecovery(in activeRoom: Room, directions: Set<MumboAudioDirection>) async {
        guard self.room === activeRoom, case .connected = connectionState else { return }
        guard loopbackMode != .server else { return }
        LiveKitAudioRackBridge.shared.detachProcessors()
        LiveKitAudioRackBridge.shared.attachProcessors()
        if directions.contains(.input), isInputCaptureExpected, !isChannelUplinkPaused {
            _ = try? await activeRoom.localParticipant.setMicrophone(
                enabled: true,
                captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                publishOptions: microphonePublishOptions(from: audioProcessingConfig)
            )
            LiveKitAudioRackBridge.shared.healthTracker.recordInputCallback()
            lastPublishedAudioConfig = audioProcessingConfig
        }
    }

    private func startObservingRouteChanges() {
        #if os(iOS)
        stopObservingRouteChanges()
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
            else {
                return
            }
            var previousInputs: [MumboAudioRoutePortDescriptor] = []
            var previousOutputs: [MumboAudioRoutePortDescriptor] = []
            if reason == .oldDeviceUnavailable,
               let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription {
                previousInputs = previousRoute.inputs.map {
                    MumboAudioRoutePortDescriptor(id: $0.uid, name: $0.portName)
                }
                previousOutputs = previousRoute.outputs.map {
                    MumboAudioRoutePortDescriptor(id: $0.uid, name: $0.portName)
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if reason == .newDeviceAvailable {
                    self.bluetoothMuteLock.lock(
                        savedMuted: self.isMuted,
                        nowUptimeNs: mumboMonotonicNowNs()
                    )
                }
                if reason == .oldDeviceUnavailable {
                    self.handleIOSOldDeviceUnavailable(
                        previousInputs: previousInputs,
                        previousOutputs: previousOutputs
                    )
                } else if reason == .newDeviceAvailable || reason == .categoryChange {
                    self.handleAudioDeviceUpdate()
                }
            }
        }
        #endif
    }

    private func stopObservingRouteChanges() {
        #if os(iOS)
        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            routeChangeObserver = nil
        }
        #endif
    }

    // MARK: - iOS 17+ AVAudioApplication Hardware Mute Sync (Safe macOS Fallback)

    private func startObservingHardwareInputMuteChanges() {
        #if os(iOS)
        guard #available(iOS 17.0, *) else { return }
        stopObservingHardwareInputMuteChanges()
        inputMuteChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let muted = notification.userInfo?[AVAudioApplication.muteStateKey] as? Bool else {
                return
            }
            Task { @MainActor [weak self] in
                await self?.handleHardwareInputMuteNotification(muted)
            }
        }
        #endif
    }

    private func stopObservingHardwareInputMuteChanges() {
        #if os(iOS)
        if let observer = inputMuteChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            inputMuteChangeObserver = nil
        }
        #endif
    }

    private func syncAppMuteToHardware() {
        let command = hardwareMuteSync.syncAppToHardware(effectiveMuted: isEffectiveInputMuted)
        if case let .setHardwareInputMuted(targetMuted) = command {
            applyHardwareInputMuted(targetMuted)
        }
    }

    private func applyHardwareInputMuted(_ muted: Bool) {
        #if os(iOS)
        guard #available(iOS 17.0, *) else {
            hardwareMuteSync.recordHardwareSyncResult(targetMuted: muted, succeeded: false)
            return
        }
        do {
            try AVAudioApplication.shared.setInputMuted(muted)
            hardwareMuteSync.recordHardwareSyncResult(targetMuted: muted, succeeded: true)
        } catch {
            hardwareMuteSync.recordHardwareSyncResult(targetMuted: muted, succeeded: false)
        }
        #else
        hardwareMuteSync.recordHardwareSyncResult(targetMuted: muted, succeeded: false)
        #endif
    }

    private func handleHardwareInputMuteNotification(_ hardwareMuted: Bool) async {
        let accepted = handleSystemMuteStateUpdate(hardwareMuted)
        let reaction = hardwareMuteSync.handleHardwareMuteNotification(
            hardwareMuted: hardwareMuted,
            isServerMuted: isServerMuted,
            isServerDeafened: isServerDeafened,
            isDeafened: isDeafened,
            bluetoothLockAccepted: accepted
        )
        switch reaction {
        case .ignore:
            return
        case let .reassertHardwareMuted(targetMuted):
            applyHardwareInputMuted(targetMuted)
        case let .applyAppMute(muted, shouldUndeafen):
            if shouldUndeafen {
                try? await setDeafened(false)
            }
            try? await setMuted(muted)
            onStateChange?()
        }
    }

    // MARK: - ACL-Gated Screen Sharing & Optional Video

    public func setChannelMediaACL(_ acl: ChannelMediaACL) {
        configuredChannelMediaACL = acl
        enforceActiveMediaACL()
        onMediaStateChange?()
        onStateChange?()
    }

    public func setScreenShareEnabled(_ enabled: Bool, includeAppAudio: Bool = false) async throws {
        let preset: ScreenShareQualityPreset = videoPublishDefaults.screenShareFPS <= 30 ? .p720_30 : .p1080_60
        try await setScreenShareEnabled(
            enabled,
            config: ScreenShareCaptureOptionsConfig(
                preset: preset,
                showCursor: true,
                includeSystemAudio: includeAppAudio,
                excludeCurrentProcessAudio: true
            )
        )
    }

    public func setScreenShareEnabled(_ enabled: Bool, config: ScreenShareCaptureOptionsConfig) async throws {
        if activeVoiceStreamSplit && splitStreamManager.isConnected {
            if enabled {
                guard configuredChannelMediaACL.allowScreenShare else {
                    throw MediaPublishError.screenShareNotAllowed
                }
            }
            try await splitStreamManager.setScreenShareEnabled(
                enabled,
                config: config,
                videoPublishDefaults: videoPublishDefaults,
                channelMediaACL: configuredChannelMediaACL
            )
            isScreenShareEnabled = splitStreamManager.isScreenShareEnabled
            screenShareCaptureBackend = splitStreamManager.screenShareCaptureBackend
            onMediaStateChange?()
            rebuildParticipants()
            return
        }
        guard enabled else {
            #if os(macOS)
            if #available(macOS 13.0, *),
               let controller = screenShareCaptureControllerStorage as? ScreenShareCaptureController {
                await controller.stopCapture(in: room)
                screenShareCaptureControllerStorage = nil
            }
            #endif
            if let room, case .connected = connectionState {
                _ = try? await room.localParticipant.set(
                    source: .screenShareVideo,
                    enabled: false
                )
            }
            isScreenShareEnabled = false
            screenShareCaptureBackend = nil
            onMediaStateChange?()
            onStateChange?()
            return
        }

        guard let room, case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        guard configuredChannelMediaACL.allowScreenShare else {
            throw MediaPublishError.screenShareNotAllowed
        }
        let permissions = room.localParticipant.permissions
        sfuChannelMediaACL = Self.channelMediaACL(from: permissions)
        guard Self.allowsSource(.screenShareVideo, permissions: permissions) else {
            throw MediaPublishError.sfuPermissionDenied(source: .screenShare)
        }

        var updatedDefaults = videoPublishDefaults
        updatedDefaults.screenShareFPS = config.preset.targetFPS
        updatedDefaults.screenShareMaxBitrateBps = config.preset.maxBitrateBps
        updatedDefaults.screenShareIncludeAppAudio = config.includeSystemAudio
        videoPublishDefaults = updatedDefaults

        let publishOptions = Self.makeVideoPublishOptions(from: updatedDefaults)

        #if os(macOS)
        guard #available(macOS 12.3, *) else {
            throw MediaPublishError.unsupportedPlatform("ScreenCaptureKit requires macOS 12.3 or later.")
        }
        if #available(macOS 13.0, *), config.includeSystemAudio {
            // Route through custom ScreenCaptureKit controller to enforce
            // `SCStreamConfiguration.excludesCurrentProcessAudio = true` (echo prevention).
            let controller = (screenShareCaptureControllerStorage as? ScreenShareCaptureController)
                ?? ScreenShareCaptureController()
            screenShareCaptureControllerStorage = controller
            _ = try await controller.startCapture(
                in: room,
                config: config,
                publishOptions: publishOptions
            )
            isScreenShareEnabled = true
            screenShareCaptureBackend = .screenCaptureKit
            onMediaStateChange?()
            rebuildParticipants()
            return
        }
        let backend: ScreenShareCaptureBackend = .screenCaptureKit
        #elseif os(iOS)
        let captureOptionsPreview = Self.makeScreenShareCaptureOptions(
            from: updatedDefaults,
            preset: config.preset,
            includeAppAudio: config.includeSystemAudio,
            showCursor: config.showCursor
        )
        let backend: ScreenShareCaptureBackend = {
            if #available(iOS 27.0, *), captureOptionsPreview.useScreenCaptureKit {
                return .screenCaptureKit
            }
            return captureOptionsPreview.useBroadcastExtension ? .replayKitBroadcast : .replayKitInApp
        }()
        #else
        throw MediaPublishError.unsupportedPlatform("Screen capture is supported on macOS and iOS only.")
        #endif

        let captureOptions = Self.makeScreenShareCaptureOptions(
            from: updatedDefaults,
            preset: config.preset,
            includeAppAudio: config.includeSystemAudio,
            showCursor: config.showCursor
        )
        let publication = try await room.localParticipant.set(
            source: .screenShareVideo,
            enabled: true,
            captureOptions: captureOptions,
            publishOptions: publishOptions
        )
        let active = (publication != nil) || room.localParticipant.isScreenShareEnabled()
        isScreenShareEnabled = active
        screenShareCaptureBackend = active ? backend : nil
        onMediaStateChange?()
        rebuildParticipants()
    }

    /// Sets independent remote stream audio volume (`0.0...2.0` UI mapped within LiveKit `0.0...10.0`),
    /// kept separate from `Track.Source.microphone` voice playout and priority speaker ducking.
    public func setRemoteStreamAudioVolume(trackID: String, volume: Double) async {
        let clamped = max(0.0, min(2.0, volume.isFinite ? volume : 1.0))
        remoteStreamAudioVolumes[trackID] = clamped
        if activeVoiceStreamSplit && splitStreamManager.isConnected {
            await splitStreamManager.setRemoteStreamAudioVolume(trackID: trackID, volume: clamped)
            return
        }
        applyRemoteStreamAudioState(trackID: trackID)
    }

    /// Independently mutes/unmutes a remote stream's audio track (`screenShareAudio` or WHIP audio).
    public func setRemoteStreamAudioMuted(trackID: String, muted: Bool) async {
        if muted {
            remoteStreamAudioMutedIDs.insert(trackID)
        } else {
            remoteStreamAudioMutedIDs.remove(trackID)
        }
        if activeVoiceStreamSplit && splitStreamManager.isConnected {
            await splitStreamManager.setRemoteStreamAudioMuted(trackID: trackID, muted: muted)
            return
        }
        applyRemoteStreamAudioState(trackID: trackID)
    }

    public func videoQoSSnapshot(for trackID: String) -> VideoQoSSnapshot? {
        videoQoSSnapshotsByTrackID[trackID]
    }

    public func hasRenderableVideoTrack(trackID: String) -> Bool {
        videoTrack(for: trackID) != nil
    }

    /// Resolves the live `VideoTrack` for `LiveKitVideoViewFactory` without exposing LiveKit in `MumboUI`.
    public func videoTrack(for trackID: String) -> VideoTrack? {
        if activeVoiceStreamSplit, let splitTrack = splitStreamManager.videoTrack(for: trackID) {
            return splitTrack
        }
        guard let room else { return nil }
        for pub in room.localParticipant.trackPublications.values {
            if pub.kind == .video, pub.sid.stringValue == trackID, let track = pub.track as? VideoTrack {
                return track
            }
        }
        for remote in room.remoteParticipants.values {
            for pub in remote.trackPublications.values {
                if pub.kind == .video, pub.sid.stringValue == trackID, let track = pub.track as? VideoTrack {
                    return track
                }
            }
        }
        return nil
    }

    private func applyRemoteStreamAudioState(trackID: String) {
        guard let room else { return }
        var updates: [(RemoteAudioTrack, Double)] = []
        for remote in room.remoteParticipants.values {
            let matchedVideo = remote.trackPublications.values.first {
                $0.kind == .video && $0.sid.stringValue == trackID
            }
            for pub in remote.trackPublications.values where pub.kind == .audio {
                let isDirectAudioMatch = pub.sid.stringValue == trackID
                let isStreamAudioForVideo = (matchedVideo != nil) && Self.isStreamAudioPublication(pub, on: remote)
                guard isDirectAudioMatch || isStreamAudioForVideo else { continue }
                if let audioTrack = pub.track as? RemoteAudioTrack {
                    let volume = effectiveStreamAudioVolume(for: pub, on: remote)
                    updates.append((audioTrack, volume))
                }
            }
        }
        // Route through the serial volume update queue so there is zero race with voice/ducking updates.
        enqueueRemoteVolumeUpdates(updates)
    }

    static func filterUnsubscribedAudioItems<T>(
        _ items: [T],
        isAudio: (T) -> Bool,
        isSubscribed: (T) -> Bool
    ) -> [T] {
        items.filter { isAudio($0) && !isSubscribed($0) }
    }

    static func subscribeAudioPublicationsConcurrently<T: Sendable>(
        _ items: [T],
        subscribe: @escaping @Sendable (T) async -> Void
    ) async {
        guard !items.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for item in items {
                group.addTask {
                    await subscribe(item)
                }
            }
        }
    }

    private func subscribeExistingAudioTracks(in room: Room) async {
        let routing = downlinkAudioRouting
        var subscribeTargets: [RemoteTrackPublication] = []
        var unsubscribeTargets: [RemoteTrackPublication] = []
        var muteBeforeUnsubscribe: [(RemoteAudioTrack, Double)] = []
        for remote in room.remoteParticipants.values {
            let remoteID = remote.identity?.stringValue
            for publication in remote.trackPublications.values {
                guard publication.kind == .audio,
                      let remotePub = publication as? RemoteTrackPublication else {
                    continue
                }
                let isStreamAudio = Self.isStreamAudioPublication(publication, on: remote, mixerIdentity: routing.mixerIdentity)
                let shouldSub = LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                    participantIdentity: remoteID,
                    publicationName: publication.name,
                    isStreamAudio: isStreamAudio,
                    routing: routing
                )
                if shouldSub && !publication.isSubscribed {
                    subscribeTargets.append(remotePub)
                } else if !shouldSub && publication.isSubscribed {
                    if let audioTrack = publication.track as? RemoteAudioTrack {
                        muteBeforeUnsubscribe.append((audioTrack, 0.0))
                    }
                    unsubscribeTargets.append(remotePub)
                }
            }
        }
        if !muteBeforeUnsubscribe.isEmpty {
            enqueueRemoteVolumeUpdates(muteBeforeUnsubscribe)
        }
        await Self.subscribeAudioPublicationsConcurrently(unsubscribeTargets) { remotePub in
            try? await remotePub.set(subscribed: false)
        }
        guard !Task.isCancelled else { return }
        await Self.subscribeAudioPublicationsConcurrently(subscribeTargets) { remotePub in
            try? await remotePub.set(subscribed: true)
        }
        guard !Task.isCancelled else { return }
        notifyAlreadySubscribedMixTrackIfNeeded(in: room)
    }

    private func resetAudioSubscriptionReconciliation() {
        audioSubscriptionReconcileTask?.cancel()
        audioSubscriptionReconcileTask = nil
        audioSubscriptionReconcileState.reset()
    }

    private func muteDisallowedSubscribedAudioTracks(in room: Room) {
        let routing = downlinkAudioRouting
        var muteUpdates: [(RemoteAudioTrack, Double)] = []
        for remote in room.remoteParticipants.values {
            let remoteID = remote.identity?.stringValue
            for publication in remote.trackPublications.values {
                guard publication.kind == .audio,
                      let audioTrack = publication.track as? RemoteAudioTrack else {
                    continue
                }
                let isStreamAudio = Self.isStreamAudioPublication(
                    publication,
                    on: remote,
                    mixerIdentity: routing.mixerIdentity
                )
                if LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                    participantIdentity: remoteID,
                    publicationName: publication.name,
                    isStreamAudio: isStreamAudio,
                    isCurrentlySubscribed: publication.isSubscribed,
                    routing: routing
                ) {
                    muteUpdates.append((audioTrack, 0.0))
                }
            }
        }
        if !muteUpdates.isEmpty {
            enqueueRemoteVolumeUpdates(muteUpdates)
        }
    }

    private func reconcileAudioSubscriptions(in room: Room, holdMixTrackMuted shouldHold: Bool = false) {
        let expectedGeneration = connectionGeneration
        let reconcileGen = audioSubscriptionReconcileState.beginReconciliation(holdMixTrackMuted: shouldHold)
        audioSubscriptionReconcileTask?.cancel()
        audioSubscriptionReconcileTask = Task { @MainActor [weak self, weak sourceRoom = room] in
            defer {
                self?.audioSubscriptionReconcileState.finishReconciliation(generation: reconcileGen)
            }
            guard let self,
                  let activeRoom = self.room,
                  let sourceRoom,
                  sourceRoom === activeRoom,
                  self.connectionGeneration == expectedGeneration,
                  self.audioSubscriptionReconcileState.generation == reconcileGen else {
                return
            }
            await self.subscribeExistingAudioTracks(in: activeRoom)
            guard !Task.isCancelled,
                  let currentRoom = self.room,
                  currentRoom === activeRoom,
                  self.connectionGeneration == expectedGeneration,
                  self.audioSubscriptionReconcileState.generation == reconcileGen else {
                return
            }
            self.audioSubscriptionReconcileState.finishReconciliation(generation: reconcileGen)
            self.updateDuckingAndPlayoutVolumes(in: currentRoom)
            self.rebuildParticipants()
        }
    }

    private func notifyAlreadySubscribedMixTrackIfNeeded(in room: Room) {
        let routing = downlinkAudioRouting
        guard routing.subscribeMixTrack, !routing.mixTrackName.isEmpty else { return }
        for remote in room.remoteParticipants.values {
            guard Self.isMixerServiceParticipant(remote.identity?.stringValue, mixerIdentity: routing.mixerIdentity) else {
                continue
            }
            for pub in remote.trackPublications.values where pub.kind == .audio && pub.isSubscribed && pub.name == routing.mixTrackName {
                onDownlinkAudioMixEvent?(.mixTrackSubscribed(trackName: pub.name))
                return
            }
        }
    }

    static func isStreamAudioPublication(
        _ publication: TrackPublication,
        on participant: RemoteParticipant,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> Bool {
        if Self.isMixerServiceParticipant(participant.identity?.stringValue, mixerIdentity: mixerIdentity) {
            return false
        }
        return publication.source == .screenShareAudio || isWhipParticipant(participant, mixerIdentity: mixerIdentity)
    }

    private func effectiveStreamAudioVolume(for publication: TrackPublication, on participant: RemoteParticipant) -> Double {
        if isDeafened {
            return 0.0
        }
        let audioSID = publication.sid.stringValue
        let associatedVideoSID: String? = {
            if publication.source == .screenShareAudio,
               let screenPub = participant.trackPublications.values.first(where: { $0.kind == .video && $0.source == .screenShareVideo }) {
                return screenPub.sid.stringValue
            }
            return participant.trackPublications.values.first { $0.kind == .video }?.sid.stringValue
        }()
        let isMuted = remoteStreamAudioMutedIDs.contains(audioSID)
            || (associatedVideoSID.map { remoteStreamAudioMutedIDs.contains($0) } ?? false)
        if isMuted {
            return 0.0
        }
        let uiVolume = remoteStreamAudioVolumes[audioSID]
            ?? associatedVideoSID.flatMap { remoteStreamAudioVolumes[$0] }
            ?? 1.0
        return min(10.0, max(0.0, uiVolume.isFinite ? uiVolume : 1.0))
    }

    static func isWhipParticipant(
        _ participant: RemoteParticipant,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> Bool {
        if Self.isMixerServiceParticipant(participant.identity?.stringValue, mixerIdentity: mixerIdentity) {
            return false
        }
        if let id = participant.identity?.stringValue.lowercased(), id.hasPrefix("whip-") || id.hasPrefix("ingress-") {
            return true
        }
        if participant.attributes["mumbo.source"] == "whip" {
            return true
        }
        if let meta = participant.metadata?.lowercased(), meta.contains("\"whip\"") {
            return true
        }
        return false
    }

    public func setCameraEnabled(_ enabled: Bool) async throws {
        guard enabled else {
            if let room, case .connected = connectionState {
                _ = try? await room.localParticipant.setCamera(enabled: false)
            }
            isCameraEnabled = false
            onMediaStateChange?()
            onStateChange?()
            return
        }

        guard let room, case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        guard configuredChannelMediaACL.allowVideo else {
            throw MediaPublishError.videoNotAllowed
        }
        let permissions = room.localParticipant.permissions
        sfuChannelMediaACL = Self.channelMediaACL(from: permissions)
        guard Self.allowsSource(.camera, permissions: permissions) else {
            throw MediaPublishError.sfuPermissionDenied(source: .camera)
        }

        let captureOptions = Self.makeCameraCaptureOptions(from: videoPublishDefaults)
        let publishOptions = Self.makeVideoPublishOptions(from: videoPublishDefaults)
        let publication = try await room.localParticipant.setCamera(
            enabled: true,
            captureOptions: captureOptions,
            publishOptions: publishOptions
        )
        isCameraEnabled = (publication != nil) || room.localParticipant.isCameraEnabled()
        onMediaStateChange?()
        rebuildParticipants()
    }

    public func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async throws {
        if activeVoiceStreamSplit && splitStreamManager.isConnected {
            try await splitStreamManager.setRemoteVideoTrackSubscribed(trackID: trackID, subscribed: subscribed)
            rebuildParticipants()
            return
        }
        guard let room, case .connected = connectionState else {
            throw MediaPublishError.notConnected
        }
        var target: RemoteTrackPublication?
        for remote in room.remoteParticipants.values {
            if let pub = remote.trackPublications.values.first(where: {
                $0.kind == .video && $0.sid.stringValue == trackID
            }) as? RemoteTrackPublication {
                target = pub
                break
            }
        }
        guard let target else {
            throw MediaPublishError.trackNotFound(trackID: trackID)
        }
        try await target.set(subscribed: subscribed)
        rebuildParticipants()
    }

    private func enforceActiveMediaACL() {
        let effective = channelMediaACL
        if !effective.allowScreenShare && isScreenShareEnabled {
            Task { @MainActor [weak self] in
                try? await self?.setScreenShareEnabled(false)
            }
        }
        if !effective.allowVideo && isCameraEnabled {
            Task { @MainActor [weak self] in
                try? await self?.setCameraEnabled(false)
            }
        }
    }

    static func makeScreenShareCaptureOptions(
        from defaults: VideoPublishDefaults,
        preset: ScreenShareQualityPreset = .p1080_60,
        includeAppAudio: Bool,
        showCursor: Bool = true
    ) -> ScreenShareCaptureOptions {
        let dimensions: Dimensions
        switch preset {
        case .p720_30:
            dimensions = .h720_169
        case .p1080_60:
            dimensions = .h1080_169
        case .source:
            dimensions = Dimensions(width: Int32(preset.targetWidth), height: Int32(preset.targetHeight))
        }
        return ScreenShareCaptureOptions(
            dimensions: dimensions,
            fps: max(1, min(preset.targetFPS, defaults.screenShareFPS)),
            showCursor: showCursor,
            appAudio: includeAppAudio,
            useBroadcastExtension: ScreenShareCaptureOptions.defaultToBroadcastExtension,
            useScreenCaptureKit: true,
            includeCurrentApplication: false
        )
    }

    private static func makeCameraCaptureOptions(from defaults: VideoPublishDefaults) -> CameraCaptureOptions {
        CameraCaptureOptions(
            dimensions: .h720_169,
            fps: defaults.cameraFPS
        )
    }

    static func makeVideoPublishOptions(from defaults: VideoPublishDefaults) -> VideoPublishOptions {
        VideoPublishOptions(
            encoding: VideoEncoding(
                maxBitrate: defaults.cameraMaxBitrateBps,
                maxFps: defaults.cameraFPS
            ),
            screenShareEncoding: VideoEncoding(
                maxBitrate: defaults.screenShareMaxBitrateBps,
                maxFps: defaults.screenShareFPS
            ),
            simulcast: defaults.simulcast
        )
    }

    private static func channelMediaACL(from permissions: ParticipantPermissions) -> ChannelMediaACL {
        guard permissions.canPublish else { return .audioOnly }
        let sources = permissions.canPublishSources
        if sources.isEmpty {
            // Empty canPublishSources means the SFU did not restrict publish sources.
            return ChannelMediaACL(allowScreenShare: true, allowVideo: true)
        }
        return ChannelMediaACL(
            allowScreenShare: sources.contains(Track.Source.screenShareVideo.rawValue),
            allowVideo: sources.contains(Track.Source.camera.rawValue)
        )
    }

    static func allowsSource(_ source: Track.Source, permissions: ParticipantPermissions) -> Bool {
        guard permissions.canPublish else { return false }
        let sources = permissions.canPublishSources
        return sources.isEmpty || sources.contains(source.rawValue)
    }

    public func selectInputDevice(id: String) async throws {
        let manager = AudioManager.shared
        if MumboAudioDevice.isSystemDefaultSelection(id) {
            followsSystemDefaultInput = true
            selectedInputDeviceID = nil
            #if os(macOS)
            manager.inputDevice = manager.defaultInputDevice
            #endif
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(nil)
            #endif
        } else if let device = manager.inputDevices.first(where: { $0.deviceId == id }) {
            followsSystemDefaultInput = false
            selectedInputDeviceID = device.deviceId
            #if os(macOS)
            manager.inputDevice = device
            #endif
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(device.deviceId)
            #endif
        } else if inputDevices.contains(where: { $0.id == id }) {
            followsSystemDefaultInput = false
            selectedInputDeviceID = id
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(id)
            #endif
        } else {
            // Unplugged or unknown device ID — fall back safely to System Default.
            followsSystemDefaultInput = true
            selectedInputDeviceID = nil
            #if os(macOS)
            manager.inputDevice = manager.defaultInputDevice
            #endif
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(nil)
            #endif
        }
        refreshAudioDevices()
        routeChangeDebouncer.setBaseline(currentRouteFingerprint())
        onStateChange?()
    }

    public func setInputChannelMapping(_ mapping: MumboInputChannelMapping) {
        let previous = inputChannelMapping
        let channelCount = selectedInputDeviceChannelCount()
        let clamped = mapping.clamped(forDeviceChannelCount: channelCount)
        inputChannelMapping = clamped
        LiveKitAudioRackBridge.shared.syncInputChannelMapping(clamped, deviceChannelCount: channelCount)
        if clamped != previous {
            onStateChange?()
        }
    }

    private func selectedInputDeviceChannelCount() -> Int {
        if let selectedID = selectedInputDeviceID,
           let device = inputDevices.first(where: { $0.id == selectedID }) {
            return device.channelCount
        }
        return inputDevices.first(where: \.isDefault)?.channelCount ?? 2
    }

    private func syncInputChannelMappingToBridge() {
        let channelCount = selectedInputDeviceChannelCount()
        let clamped = inputChannelMapping.clamped(forDeviceChannelCount: channelCount)
        inputChannelMapping = clamped
        LiveKitAudioRackBridge.shared.syncInputChannelMapping(clamped, deviceChannelCount: channelCount)
    }

    public func selectOutputDevice(id: String) async throws {
        let manager = AudioManager.shared
        if MumboAudioDevice.isSystemDefaultSelection(id) {
            followsSystemDefaultOutput = true
            selectedOutputDeviceID = nil
            #if os(macOS)
            manager.outputDevice = manager.defaultOutputDevice
            #endif
        } else if let device = manager.outputDevices.first(where: { $0.deviceId == id }) {
            followsSystemDefaultOutput = false
            selectedOutputDeviceID = device.deviceId
            #if os(macOS)
            manager.outputDevice = device
            #endif
        } else if outputDevices.contains(where: { $0.id == id }) {
            followsSystemDefaultOutput = false
            selectedOutputDeviceID = id
        } else {
            // Unplugged or unknown device ID — fall back safely to System Default.
            followsSystemDefaultOutput = true
            selectedOutputDeviceID = nil
            #if os(macOS)
            manager.outputDevice = manager.defaultOutputDevice
            #endif
        }
        refreshAudioDevices()
        routeChangeDebouncer.setBaseline(currentRouteFingerprint())
        onStateChange?()
    }

    public func setGlobalOutputVolume(_ volume: Double) {
        let resolved = MumboPreferencesStore.snapGlobalOutputVolume(volume)
        guard abs(resolved - globalOutputVolume) > 0.000_001 else { return }
        globalOutputVolume = resolved
        if let room {
            applyAllRemoteAudioPlayoutVolumes(in: room)
        }
        onStateChange?()
    }

    public func setSpeakerOutputPreferred(_ preferred: Bool) {
        isSpeakerOutputPreferred = preferred
        #if os(iOS)
        if mediaPlaneState != .disconnected {
            AudioManager.shared.isSpeakerOutputPreferred = preferred
        }
        callAudioSession.setSpeakerPreferred(preferred)
        #endif
        onStateChange?()
    }

    public func setParticipantVolume(id: String, volume: Double) async {
        // LiveKit Swift SDK `RemoteAudioTrack.volume` supports 0.0...10.0; clamp strictly to 0.0...3.0 (0%–300%).
        let clamped = ParticipantAudioPreference.clampVolume(volume)
        if abs(clamped - ParticipantAudioPreference.defaultVolume) <= 0.000_001 {
            participantVolumes.removeValue(forKey: id)
        } else {
            participantVolumes[id] = clamped
        }
        if let room,
           LiveKitAudioMixPolicy.shouldApplyLocalPlayoutUpdateOnVolumeMutation(for: id, routing: downlinkAudioRouting) {
            updateDuckingAndPlayoutVolumes(in: room)
        }
        rebuildParticipants()
    }

    public func setParticipantLocalMuted(id: String, muted: Bool) async {
        if muted {
            locallyMutedParticipantIDs.insert(id)
        } else {
            locallyMutedParticipantIDs.remove(id)
        }
        if let room,
           LiveKitAudioMixPolicy.shouldApplyLocalPlayoutUpdateOnVolumeMutation(for: id, routing: downlinkAudioRouting) {
            updateDuckingAndPlayoutVolumes(in: room)
        }
        rebuildParticipants()
    }

    public func setDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting) {
        let previous = downlinkAudioRouting
        downlinkAudioRouting = routing
        if let room {
            let needsSubscriptionSync = LiveKitAudioMixPolicy.needsSubscriptionReconciliation(
                from: previous,
                to: routing
            )
            if needsSubscriptionSync {
                // Anti-double-audio: synchronously pre-mute tracks slated for unsubscribe without
                // unmuting the destination mix/raw tracks prematurely. `reconcileAudioSubscriptions`
                // runs `updateDuckingAndPlayoutVolumes` only after unsubscribes complete.
                muteDisallowedSubscribedAudioTracks(in: room)
                let shouldHoldMixMuted = LiveKitAudioMixPolicy.shouldHoldMixTrackMutedDuringReconciliation(
                    from: previous,
                    to: routing
                )
                reconcileAudioSubscriptions(in: room, holdMixTrackMuted: shouldHoldMixMuted)
            } else {
                updateDuckingAndPlayoutVolumes(in: room)
            }
            rebuildParticipants()
        } else if previous.status != routing.status {
            onStateChange?()
        }
    }

    public func muteAndUnsubscribeRawAudioTrack(
        for identity: String,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let room,
              !isActiveMixerParticipant(identity),
              let remote = room.remoteParticipants.values.first(where: { $0.identity?.stringValue == identity }) else {
            completion()
            return
        }
        var muteUpdates: [(RemoteAudioTrack, Double)] = []
        var pubsToUnsubscribe: [RemoteTrackPublication] = []
        for pub in remote.trackPublications.values where pub.kind == .audio && pub.isSubscribed {
            guard !Self.isStreamAudioPublication(pub, on: remote, mixerIdentity: downlinkAudioRouting.mixerIdentity) else {
                continue
            }
            if let audioTrack = pub.track as? RemoteAudioTrack {
                muteUpdates.append((audioTrack, 0.0))
            }
            if let remotePub = pub as? RemoteTrackPublication {
                pubsToUnsubscribe.append(remotePub)
            }
        }
        if !muteUpdates.isEmpty {
            enqueueRemoteVolumeUpdates(muteUpdates)
        }
        guard !pubsToUnsubscribe.isEmpty else {
            completion()
            return
        }
        let expectedGen = connectionGeneration
        Task { @MainActor [weak self] in
            await Self.subscribeAudioPublicationsConcurrently(pubsToUnsubscribe) { remotePub in
                try? await remotePub.set(subscribed: false)
            }
            guard let self, self.connectionGeneration == expectedGen else {
                completion()
                return
            }
            completion()
        }
    }

    public func setPrioritySpeakerDuckingConfig(_ config: PrioritySpeakerDuckingConfig) {
        duckingController.config = config
        if let room {
            updateDuckingAndPlayoutVolumes(in: room)
        }
    }

    public func setPrioritySpeakerOverrides(_ participantIDs: Set<String>) {
        prioritySpeakerOverrides = participantIDs
        if let room {
            updateDuckingAndPlayoutVolumes(in: room)
            rebuildParticipants()
        }
    }

    /// Updates audio profile, Opus parameters, and noise cancellation mode.
    /// Strict Audio Lifecycle Rule (#27): never activates `AudioManager` or microphone
    /// capture while disconnected.
    public func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws {
        let normalized = config.normalized()
        baseChannelAudioProcessingConfig = normalized
        try await applyAudioProcessingConfig(normalized)
    }

    /// Updates user audio quality preferences (target bitrate, Hi-Res mode, voice processing)
    /// and dynamically updates/republishes the active LiveKit audio track when connected.
    /// Strict Audio Lifecycle Rule (#27): never activates `AudioManager` or microphone
    /// capture while disconnected.
    public func setAudioQualityPreferences(_ preferences: UserAudioQualityPreferences) {
        userAudioQualityPreferences = preferences
        let updated = baseChannelAudioProcessingConfig.applyingUserPreferences(
            preferences,
            policyCeilingBps: activePolicyCeilingBps
        )
        audioProcessingConfig = updated
        syncPostVADAGCState()

        guard room != nil, case .connected = connectionState else {
            onStateChange?()
            return
        }

        audioRepublishCoordinator.enqueue { [weak self] expectedGeneration in
            guard let self else { return }
            try? await self.applyAudioProcessingConfig(updated, expectedGeneration: expectedGeneration)
        }
    }

    private func applyAudioProcessingConfig(
        _ config: AudioProcessingConfig,
        expectedGeneration: UInt64? = nil
    ) async throws {
        let normalized = config.normalized()
        audioProcessingConfig = normalized
        syncPostVADAGCState()

        guard let room, case .connected = connectionState else {
            onStateChange?()
            return
        }
        if let expectedGeneration, expectedGeneration != audioRepublishCoordinator.generation {
            return
        }

        let allowPlatformVPIO = !normalized.preferNonDuckingVoiceMode
        _ = await audioEngineLifecycle.applyPlatformVoiceProcessingPolicy(
            generation: connectionGeneration,
            allowPlatformVoiceProcessing: allowPlatformVPIO
        )
        guard self.room === room, case .connected = connectionState else {
            audioProcessingBackendStatus = nil
            return
        }
        if let expectedGeneration, expectedGeneration != audioRepublishCoordinator.generation {
            return
        }

        detachNoiseCancellationProcessor()
        attachNoiseCancellationProcessorIfNeeded()

        let processingOptions = LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: normalized)
        for publication in room.localParticipant.audioTracks {
            if let localTrack = publication.track as? LocalAudioTrack {
                _ = try? localTrack.setAudioProcessingOptions(processingOptions)
            }
        }

        try await audioRepublishCoordinator.republishIfNeeded(
            target: normalized,
            expectedGeneration: expectedGeneration,
            canPublish: { [weak self] in
                guard let self, self.room === room, case .connected = self.connectionState else {
                    return false
                }
                return !self.isMuted && !self.isDeafened && !self.isChannelUplinkPaused && self.loopbackMode != .server
            },
            disableMicrophone: {
                try await room.localParticipant.setMicrophone(enabled: false)
            },
            enableMicrophone: { target in
                try await room.localParticipant.setMicrophone(
                    enabled: true,
                    captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: target),
                    publishOptions: self.microphonePublishOptions(from: target)
                )
            }
        )

        refreshAudioProcessingBackendStatus()
        onStateChange?()
    }

    /// Refreshes the live resolved audio processing backend readback strictly while connected.
    private func refreshAudioProcessingBackendStatus() {
        guard room != nil, case .connected = connectionState else {
            audioProcessingBackendStatus = nil
            return
        }
        audioProcessingBackendStatus = audioEngineLifecycle.readAudioProcessingBackendStatus()
    }

    /// Registers an optional client-side `NoiseCancellationProvider` plugin.
    /// Cloud-only unavailable providers (such as Krisp on OSS SFUs) are ignored cleanly.
    /// Strict Audio Lifecycle Rule (#27): never touches `AudioManager` while disconnected.
    public func setNoiseCancellationProvider(_ provider: (any NoiseCancellationProvider)?) async {
        if let provider, provider.isCloudOnly && !provider.isAvailable {
            noiseCancellationProvider = nil
        } else {
            noiseCancellationProvider = provider
        }

        guard room != nil, case .connected = connectionState else {
            onStateChange?()
            return
        }

        detachNoiseCancellationProcessor()
        attachNoiseCancellationProcessorIfNeeded()
        onStateChange?()
    }

    @discardableResult
    private func attachNoiseCancellationProcessorIfNeeded() -> NoiseCancellationAttachmentDecision {
        let isEligible = LiveKitAudioProfileMapper.canAttachNoiseCancellationProvider(
            noiseCancellationProvider,
            for: audioProcessingConfig
        )
        let desiredProvider = isEligible ? noiseCancellationProvider : nil
        let activeProcessorIsInstalledAtHead: Bool = {
            guard let ncProcessor else { return false }
            return AudioManager.shared.capturePostProcessingDelegate === ncProcessor
        }()
        let decision = NoiseCancellationAttachmentPlanner.decide(
            isEligible: isEligible,
            activeProviderObjectID: ncProcessor.map { ObjectIdentifier($0.provider) },
            desiredProviderObjectID: desiredProvider.map { ObjectIdentifier($0) },
            activeProcessorIsInstalledAtHead: activeProcessorIsInstalledAtHead
        )
        switch decision {
        case .keepExisting, .none:
            return decision
        case .detachOnly:
            detachNoiseCancellationProcessor()
            return decision
        case .detachAndAttach:
            detachNoiseCancellationProcessor()
            guard let provider = desiredProvider else { return .detachOnly }
            let existing = AudioManager.shared.capturePostProcessingDelegate
            let processor = LiveKitNoiseCancellationProcessor(provider: provider, downstream: existing)
            ncProcessor = processor
            AudioManager.shared.capturePostProcessingDelegate = processor
            return decision
        case .attach:
            guard let provider = desiredProvider else { return .none }
            let existing = AudioManager.shared.capturePostProcessingDelegate
            let processor = LiveKitNoiseCancellationProcessor(provider: provider, downstream: existing)
            ncProcessor = processor
            AudioManager.shared.capturePostProcessingDelegate = processor
            return decision
        }
    }

    private func detachNoiseCancellationProcessor() {
        guard let processor = ncProcessor else { return }
        ncProcessor = nil
        if AudioManager.shared.capturePostProcessingDelegate === processor {
            AudioManager.shared.capturePostProcessingDelegate = processor.downstream
        }
        processor.provider.reset()
    }

    public func sendChatMessage(_ text: String) async throws {
        guard let room, case .connected = connectionState else {
            throw LiveKitError(.invalidState, message: "Not connected to a voice room.")
        }
        if chatTransportMode == .textStream {
            try await sendTextStream(
                text,
                topic: MumboRealtimeTopics.textChat,
                operation: .create,
                generated: false,
                destinationIdentities: []
            )
            return
        }
        let senderID = room.localParticipant.identity?.stringValue ?? "local"
        let senderName = (room.localParticipant.name?.isEmpty == false)
            ? room.localParticipant.name!
            : senderID
        let message = MumboChatMessage(
            senderID: senderID,
            senderName: senderName,
            channelID: activeChannelID,
            body: text
        )
        let data = try encoder.encode(message)
        try await room.localParticipant.publish(
            data: data,
            options: DataPublishOptions(topic: Self.chatTopic, reliable: true)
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
        guard let room, case .connected = connectionState else {
            throw MumboStreamError.notConnected
        }
        guard MumboRealtimeTopics.isValidTextTopic(topic) else {
            throw MumboStreamError.invalidTopic(topic)
        }
        let senderID = room.localParticipant.identity?.stringValue ?? "local"
        let senderName = (room.localParticipant.name?.isEmpty == false)
            ? room.localParticipant.name!
            : senderID
        let message = MumboTextMessage(
            topic: topic,
            senderID: senderID,
            senderName: senderName,
            channelID: activeChannelID,
            body: text,
            operation: operation,
            generated: generated
        )
        let encoded = try message.encodedPayload(maxBytes: MumboStreamLimits.maxTextBytes, encoder: encoder)
        let sdkOp: TextStreamInfo.OperationType = {
            switch operation {
            case .create: return .create
            case .update: return .update
            case .delete: return .delete
            case .reaction: return .reaction
            }
        }()
        let destinations = destinationIdentities
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { Participant.Identity(from: $0) }
        let options = StreamTextOptions(
            topic: topic,
            destinationIdentities: destinations,
            operationType: sdkOp,
            version: MumboStreamLimits.payloadVersion,
            generated: generated
        )
        _ = try await room.localParticipant.sendText(encoded, options: options)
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
        guard let room, case .connected = connectionState else {
            throw MumboStreamError.notConnected
        }
        guard MumboRealtimeTopics.isValidByteTopic(topic) else {
            throw MumboStreamError.invalidTopic(topic)
        }
        guard data.count <= MumboStreamLimits.maxByteStreamBytes else {
            throw MumboStreamError.payloadTooLarge(limit: MumboStreamLimits.maxByteStreamBytes, actual: data.count)
        }
        let destinations = destinationIdentities
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { Participant.Identity(from: $0) }
        let options = StreamByteOptions(
            topic: topic,
            destinationIdentities: destinations,
            mimeType: mimeType,
            name: name
        )
        let info = try await room.localParticipant.sendBytes(data, options: options)
        let senderID = room.localParticipant.identity?.stringValue ?? "local"
        let senderName = (room.localParticipant.name?.isEmpty == false)
            ? room.localParticipant.name!
            : senderID
        let message = MumboByteStreamMessage(
            id: info.id,
            topic: topic,
            senderID: senderID,
            senderName: senderName,
            channelID: activeChannelID,
            name: name,
            mimeType: mimeType,
            data: data,
            attributes: info.attributes
        )
        onByteStreamReceived?(message)
    }

    public func publishTelemetryFrame(
        _ payload: Data,
        trackName: String = MumboRealtimeTopics.telemetryAudioLevel,
        timestampMs: UInt64? = nil
    ) async throws {
        guard let room, case .connected = connectionState else {
            throw MumboStreamError.notConnected
        }
        guard MumboRealtimeTopics.isValidTelemetryTopic(trackName) else {
            throw MumboStreamError.invalidTopic(trackName)
        }
        guard payload.count <= MumboStreamLimits.maxDataTrackFrameBytes else {
            throw MumboStreamError.payloadTooLarge(limit: MumboStreamLimits.maxDataTrackFrameBytes, actual: payload.count)
        }
        let track: LocalDataTrack
        if let existing = localDataTracksByName[trackName], existing.isPublished {
            track = existing
        } else {
            let published = try await room.localParticipant.publishDataTrack(name: trackName)
            localDataTracksByName[trackName] = published
            track = published
        }
        let ts = timestampMs ?? UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        try track.tryPush(frame: DataTrackFrame(payload: payload, userTimestamp: ts))
    }

    public func registerRPCHandler(method: String, handler: @escaping MumboRPCHandler) async throws {
        guard MumboRealtimeTopics.isValidRPCMethod(method) else {
            throw MumboStreamError.invalidTopic(method)
        }
        pendingRPCHandlers[method] = handler
        if let room, case .connected = connectionState {
            await room.unregisterRpcMethod(method)
            try await room.registerRpcMethod(method) { invocation in
                let req = MumboRPCInvocation(
                    requestID: invocation.requestId,
                    method: method,
                    callerIdentity: invocation.callerIdentity.stringValue,
                    payload: invocation.payload,
                    responseTimeout: invocation.responseTimeout
                )
                guard req.payload.utf8.count <= MumboStreamLimits.maxRPCPayloadBytes else {
                    throw MumboStreamError.payloadTooLarge(
                        limit: MumboStreamLimits.maxRPCPayloadBytes,
                        actual: req.payload.utf8.count
                    )
                }
                return try await handler(req)
            }
        }
    }

    public func unregisterRPCHandler(method: String) async {
        pendingRPCHandlers.removeValue(forKey: method)
        if let room {
            await room.unregisterRpcMethod(method)
        }
    }

    public func performRPC(
        destinationIdentity: String,
        method: String,
        payload: String,
        responseTimeout: TimeInterval = MumboStreamLimits.defaultRPCTimeoutSeconds
    ) async throws -> String {
        guard let room, case .connected = connectionState else {
            throw MumboStreamError.notConnected
        }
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
        do {
            return try await room.localParticipant.performRpc(
                destinationIdentity: Participant.Identity(from: dest),
                method: method,
                payload: payload,
                responseTimeout: responseTimeout,
                maxRoundTripLatency: MumboStreamLimits.defaultRPCMaxRoundTripLatencySeconds
            )
        } catch let error as RpcError {
            switch error.code {
            case RpcError.BuiltInError.connectionTimeout.code,
                 RpcError.BuiltInError.responseTimeout.code:
                throw MumboStreamError.rpcTimeout(method: method)
            case RpcError.BuiltInError.unsupportedMethod.code:
                throw MumboStreamError.rpcUnsupportedMethod(method: method)
            default:
                throw MumboStreamError.rpcFailed(code: error.code, message: error.message)
            }
        }
    }

    public func fetchConnectionStats() async -> MumboConnectionStats? {
        guard let room, case .connected = connectionState else { return nil }

        let meter = LiveKitAudioRackBridge.shared.meterSnapshot()
        let quality = Self.mapConnectionQuality(room.localParticipant.connectionQuality)

        var outboundBps: UInt64 = 0
        var inboundBps: UInt64 = 0
        var totalLost: Int64 = 0
        var rttMs: Double?
        var jitterMs: Double?
        var codecName = "opus"

        for publication in room.localParticipant.audioTracks {
            guard let stats = publication.track?.statistics else { continue }
            for out in stats.outboundRtpStream {
                outboundBps += out.bps
            }
            if rttMs == nil, let pairRTT = stats.iceCandidatePair.first?.currentRoundTripTime {
                rttMs = pairRTT * 1000.0
            }
            if let codec = stats.codec.first?.mimeType, !codec.isEmpty {
                codecName = codec
            }
        }

        for remote in room.remoteParticipants.values {
            for publication in remote.audioTracks {
                guard let stats = publication.track?.statistics else { continue }
                for inbound in stats.inboundRtpStream {
                    inboundBps += inbound.bps
                    totalLost += inbound.packetsLost ?? 0
                    if jitterMs == nil, let jitter = inbound.jitter {
                        jitterMs = jitter * 1000.0
                    }
                }
                if rttMs == nil, let pairRTT = stats.iceCandidatePair.first?.currentRoundTripTime {
                    rttMs = pairRTT * 1000.0
                }
            }
        }

        return MumboConnectionStats(
            serverName: room.name ?? activeRoomName,
            roomName: activeRoomName,
            channelName: activeChannelID,
            connectionQuality: quality.rawValue,
            rttMs: rttMs,
            inboundBitrateKbps: Double(inboundBps) / 1000.0,
            outboundBitrateKbps: Double(outboundBps) / 1000.0,
            packetsLost: totalLost,
            jitterMs: jitterMs,
            audioCodec: codecName,
            sampleRateHz: meter.sampleRateHz,
            activeInputPluginCount: meter.activeInputPlugins,
            activeMasterPluginCount: meter.activeMasterPlugins
        )
    }

    public func fetchMediaQoS() async -> MediaQoSSnapshot? {
        guard let room, case .connected = connectionState else {
            return nil
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if let cached = currentMediaQoS,
           lastQoSSampleUptime > 0,
           now >= lastQoSSampleUptime,
           (now - lastQoSSampleUptime) < Self.qosMinOnDemandIntervalNanoseconds
        {
            return cached
        }
        return sampleAndStoreMediaQoS(in: room)
    }

    // MARK: - Local & Server Audio Loopback Monitoring

    public func startLocalLoopback(gain: Double, deafened: Bool) async throws {
        await stopLoopback()
        loopbackGeneration &+= 1
        let expectedGen = loopbackGeneration

        let clampedGain = MumboLoopbackDefaults.clampGain(gain)
        let effectiveMuted = deafened || isDeafened || isServerDeafened
        loopbackGain = clampedGain
        isLoopbackOutputMuted = effectiveMuted
        localLoopbackRenderAtomics.setGain(Float(clampedGain))
        localLoopbackRenderAtomics.setMuted(effectiveMuted)

        try await ensureMicrophoneAuthorization(requestIfNeeded: true)
        guard expectedGen == loopbackGeneration else { return }

        await setChannelUplinkPaused(true)
        loopbackMode = .local
        loopbackActiveProfile = nil
        loopbackTelemetry = nil
        loopbackLevelSmoother.reset()
        // Producer & consumer were stopped by `stopLoopback()` above, so resetting here is strictly SPSC-safe.
        LiveKitAudioRackBridge.shared.resetLocalLoopbackRingBufferWhenIdle()
        LiveKitAudioRackBridge.shared.setLocalLoopback(
            enabled: true,
            gain: Float(clampedGain),
            muted: effectiveMuted
        )

        #if os(macOS) || os(iOS)
        let isRoomConnected: Bool = {
            if case .connected = connectionState, room != nil { return true }
            return false
        }()
        do {
            try startLocalLoopbackAudioEngine(useLiveKitCaptureTap: isRoomConnected)
        } catch {
            await stopLoopback()
            throw error
        }
        #endif

        guard expectedGen == loopbackGeneration else {
            await stopLoopback()
            return
        }
        isLoopbackActive = true
        startLoopbackMeteringLoop()
    }

    public func startServerLoopback(
        session: LoopbackSessionResponse,
        gain: Double,
        deafened: Bool
    ) async throws {
        await stopLoopback()
        loopbackGeneration &+= 1
        let expectedGen = loopbackGeneration

        let clampedGain = MumboLoopbackDefaults.clampGain(gain)
        let effectiveMuted = deafened || isDeafened || isServerDeafened
        loopbackGain = clampedGain
        isLoopbackOutputMuted = effectiveMuted
        localLoopbackRenderAtomics.setGain(Float(clampedGain))
        localLoopbackRenderAtomics.setMuted(effectiveMuted)

        try await ensureMicrophoneAuthorization(requestIfNeeded: true)
        guard expectedGen == loopbackGeneration else { return }

        // In `.server` mode we release the normal channel room's microphone instead of setting
        // the global `uplinkPausedFlag`, because `AudioManager.shared.capturePostProcessingDelegate`
        // is process-wide and would otherwise zero out `pubRoom`'s own published audio.
        isChannelUplinkPaused = true
        localAudioLevel = 0.0
        localLevelSmoother.reset()
        LiveKitAudioRackBridge.shared.setUplinkPaused(MumboLoopbackMode.server.pausesGlobalCaptureUplink)
        if let activeRoom = room, case .connected = connectionState {
            _ = try? await activeRoom.localParticipant.setMicrophone(enabled: false)
        }

        var profileConfig = AudioProcessingConfig.preset(session.audioProfile)
        profileConfig.preferNonDuckingVoiceMode = audioProcessingConfig.preferNonDuckingVoiceMode
        let pubOptions = RoomOptions(
            defaultAudioCaptureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: profileConfig),
            defaultAudioPublishOptions: LiveKitAudioProfileMapper.makePublishOptions(from: profileConfig),
            adaptiveStream: false,
            dynacast: false,
            singlePeerConnection: connectionOptions.singlePeerConnection
        )
        let subOptions = RoomOptions(
            defaultAudioCaptureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: profileConfig),
            defaultAudioPublishOptions: LiveKitAudioProfileMapper.makePublishOptions(from: profileConfig),
            adaptiveStream: false,
            dynacast: false,
            singlePeerConnection: connectionOptions.singlePeerConnection
        )

        let pubRoom = Room(roomOptions: pubOptions)
        let subRoom = Room(roomOptions: subOptions)
        let pubProxy = LoopbackRoomDelegateProxy(owner: self, isSubscriber: false)
        let subProxy = LoopbackRoomDelegateProxy(owner: self, isSubscriber: true)
        pubRoom.add(delegate: pubProxy)
        subRoom.add(delegate: subProxy)

        loopbackPublisherRoom = pubRoom
        loopbackSubscriberRoom = subRoom
        loopbackPublisherProxy = pubProxy
        loopbackSubscriberProxy = subProxy
        loopbackActiveProfile = session.audioProfile
        loopbackMode = .server
        loopbackLevelSmoother.reset()

        do {
            // Connect subscriber (receive-only; must auto-subscribe audio) and publisher (publish-only).
            let subConnectOptions = Self.makeConnectOptions(from: connectionOptions, autoSubscribe: true)
            let pubConnectOptions = Self.makeConnectOptions(from: connectionOptions, autoSubscribe: false)
            try await subRoom.connect(url: session.url, token: session.subscriberToken, connectOptions: subConnectOptions)
            guard expectedGen == loopbackGeneration else {
                await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
                return
            }
            applyServerLoopbackPlayoutGain(in: subRoom)

            try await pubRoom.connect(url: session.url, token: session.publisherToken, connectOptions: pubConnectOptions)
            guard expectedGen == loopbackGeneration else {
                await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
                return
            }

            try await pubRoom.localParticipant.setMicrophone(
                enabled: true,
                captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: profileConfig),
                publishOptions: LiveKitAudioProfileMapper.makePublishOptions(from: profileConfig)
            )
            guard expectedGen == loopbackGeneration else {
                await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
                return
            }

            applyServerLoopbackPlayoutGain(in: subRoom)
            isLoopbackActive = true
            startLoopbackMeteringLoop()
            startLoopbackTelemetryLoop()
        } catch {
            guard expectedGen == loopbackGeneration else {
                await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
                throw error
            }
            await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
            loopbackPublisherRoom = nil
            loopbackSubscriberRoom = nil
            loopbackPublisherProxy = nil
            loopbackSubscriberProxy = nil
            loopbackActiveProfile = nil
            loopbackMode = .off
            isLoopbackActive = false
            loopbackTelemetry = nil
            loopbackAudioLevel = 0.0
            await setChannelUplinkPaused(false)
            if let activeRoom = room, case .connected = connectionState, shouldEnableMicrophoneCapture() {
                _ = try? await activeRoom.localParticipant.setMicrophone(
                    enabled: true,
                    captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                    publishOptions: microphonePublishOptions(from: audioProcessingConfig)
                )
            }
            throw Self.mapMicrophoneErrorIfNeeded(error)
        }
    }

    public func stopLoopback() async {
        loopbackGeneration &+= 1
        loopbackTelemetryTask?.cancel()
        loopbackTelemetryTask = nil
        loopbackMeterTask?.cancel()
        loopbackMeterTask = nil

        // Strict SPSC teardown order:
        // 1) Disable producer tap (does NOT mutate readIndex).
        // 2) Stop consumer AVAudioEngine completely.
        // 3) Reset ring buffer only after both producer and consumer are idle.
        LiveKitAudioRackBridge.shared.setLocalLoopback(enabled: false, gain: 0.0, muted: true)
        #if os(macOS) || os(iOS)
        stopLocalLoopbackAudioEngine()
        #endif
        LiveKitAudioRackBridge.shared.resetLocalLoopbackRingBufferWhenIdle()

        let pubRoom = loopbackPublisherRoom
        let subRoom = loopbackSubscriberRoom
        let pubProxy = loopbackPublisherProxy
        let subProxy = loopbackSubscriberProxy
        loopbackPublisherRoom = nil
        loopbackSubscriberRoom = nil
        loopbackPublisherProxy = nil
        loopbackSubscriberProxy = nil

        let wasServer = (pubRoom != nil || subRoom != nil || loopbackMode == .server)
        loopbackMode = .off
        isLoopbackActive = false
        loopbackActiveProfile = nil
        loopbackAudioLevel = 0.0
        loopbackTelemetry = nil
        loopbackLevelSmoother.reset()

        if pubRoom != nil || subRoom != nil {
            await cleanupLoopbackRooms(pubRoom: pubRoom, pubProxy: pubProxy, subRoom: subRoom, subProxy: subProxy)
        }

        if isChannelUplinkPaused {
            await setChannelUplinkPaused(false)
        }
        if wasServer, let activeRoom = room, case .connected = connectionState {
            let shouldEnable = shouldEnableMicrophoneCapture()
            if shouldEnable {
                _ = try? await activeRoom.localParticipant.setMicrophone(
                    enabled: true,
                    captureOptions: LiveKitAudioProfileMapper.makeCaptureOptions(from: audioProcessingConfig),
                    publishOptions: microphonePublishOptions(from: audioProcessingConfig)
                )
            }
        }
    }

    public func setLoopbackGain(_ gain: Double) {
        let clamped = MumboLoopbackDefaults.clampGain(gain)
        loopbackGain = clamped
        localLoopbackRenderAtomics.setGain(Float(clamped))
        LiveKitAudioRackBridge.shared.setLocalLoopbackGain(Float(clamped))
        if let subRoom = loopbackSubscriberRoom {
            applyServerLoopbackPlayoutGain(in: subRoom)
        }
    }

    public func setLoopbackOutputMuted(_ muted: Bool) {
        let effective = muted || isDeafened || isServerDeafened
        isLoopbackOutputMuted = effective
        localLoopbackRenderAtomics.setMuted(effective)
        LiveKitAudioRackBridge.shared.setLocalLoopbackMuted(effective)
        if effective {
            loopbackAudioLevel = 0.0
            loopbackLevelSmoother.reset()
        }
        if let subRoom = loopbackSubscriberRoom {
            applyServerLoopbackPlayoutGain(in: subRoom)
        }
    }

    public func setChannelUplinkPaused(_ paused: Bool) async {
        isChannelUplinkPaused = paused
        // Only zero the global capture rack when running `.local` loopback (or resuming with `false`).
        let shouldPauseGlobalRack = paused && loopbackMode != .server
        LiveKitAudioRackBridge.shared.setUplinkPaused(shouldPauseGlobalRack)
        if paused {
            localAudioLevel = 0.0
            localLevelSmoother.reset()
        }
    }

    public func fetchLoopbackTelemetry() async -> MumboLoopbackTelemetry? {
        guard loopbackMode == .server, isLoopbackActive else { return nil }
        let snapshot = sampleServerLoopbackTelemetry()
        loopbackTelemetry = snapshot
        return snapshot
    }

    fileprivate func handleLoopbackSubscriberTrackSubscribed(sourceRoom: Room?) {
        guard let sourceRoom, sourceRoom === loopbackSubscriberRoom else { return }
        applyServerLoopbackPlayoutGain(in: sourceRoom)
    }

    private func cleanupLoopbackRooms(
        pubRoom: Room?,
        pubProxy: LoopbackRoomDelegateProxy?,
        subRoom: Room?,
        subProxy: LoopbackRoomDelegateProxy?
    ) async {
        if let pubRoom {
            if let pubProxy { pubRoom.remove(delegate: pubProxy) }
            _ = try? await pubRoom.localParticipant.setMicrophone(enabled: false)
            await pubRoom.disconnect()
        }
        if let subRoom {
            if let subProxy { subRoom.remove(delegate: subProxy) }
            await subRoom.disconnect()
        }
    }

    private func applyServerLoopbackPlayoutGain(in subRoom: Room) {
        let targetVolume = isLoopbackOutputMuted ? 0.0 : MumboLoopbackDefaults.clampGain(loopbackGain)
        var tracks: [RemoteAudioTrack] = []
        for remote in subRoom.remoteParticipants.values {
            for pub in remote.audioTracks {
                if let audioTrack = pub.track as? RemoteAudioTrack {
                    tracks.append(audioTrack)
                }
            }
        }
        guard !tracks.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for track in tracks {
                track.volume = targetVolume
            }
        }
    }

    private func startLoopbackTelemetryLoop() {
        loopbackTelemetryTask?.cancel()
        loopbackTelemetry = sampleServerLoopbackTelemetry()
        loopbackTelemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.loopbackMode == .server,
                      self.isLoopbackActive
                else {
                    break
                }
                self.loopbackTelemetry = self.sampleServerLoopbackTelemetry()
            }
        }
    }

    private func sampleServerLoopbackTelemetry() -> MumboLoopbackTelemetry {
        var rttMs: Double?
        var jitterMs: Double?
        var totalLost: Int64 = 0
        var totalReceived: UInt64 = 0
        var remoteFractionLost: Double?
        var outboundBps: UInt64 = 0
        var inboundBps: UInt64 = 0
        var sawRtpStream = false
        var codecName: String?
        var quality: MediaConnectionQuality = .unknown

        if let pubRoom = loopbackPublisherRoom {
            quality = Self.mapConnectionQuality(pubRoom.localParticipant.connectionQuality)
            for pub in pubRoom.localParticipant.audioTracks {
                guard let stats = pub.track?.statistics else { continue }
                if codecName == nil, let mime = stats.codec.first?.mimeType, !mime.isEmpty {
                    codecName = mime
                }
                if rttMs == nil {
                    let pair = stats.transportStats?.selectedCandidatePairId.flatMap { id in
                        stats.iceCandidatePair.first(where: { $0.id == id })
                    } ?? stats.iceCandidatePair.first(where: { $0.nominated == true })
                        ?? stats.iceCandidatePair.first
                    if let pairRTT = pair?.currentRoundTripTime {
                        rttMs = pairRTT * 1000.0
                    }
                }
                for out in stats.outboundRtpStream {
                    sawRtpStream = true
                    outboundBps += out.bps
                }
                if let remoteInbound = stats.remoteInboundRtpStream.first {
                    if rttMs == nil, let rrtt = remoteInbound.roundTripTime {
                        rttMs = rrtt * 1000.0
                    }
                    if remoteFractionLost == nil, let frac = remoteInbound.fractionLost {
                        remoteFractionLost = frac
                    }
                }
            }
        }

        if let subRoom = loopbackSubscriberRoom {
            if quality == .unknown {
                quality = Self.mapConnectionQuality(subRoom.localParticipant.connectionQuality)
            }
            for remote in subRoom.remoteParticipants.values {
                for pub in remote.audioTracks {
                    guard let stats = pub.track?.statistics else { continue }
                    if codecName == nil, let mime = stats.codec.first?.mimeType, !mime.isEmpty {
                        codecName = mime
                    }
                    for inbound in stats.inboundRtpStream {
                        sawRtpStream = true
                        inboundBps += inbound.bps
                        totalLost += max(Int64(0), inbound.packetsLost ?? 0)
                        totalReceived += inbound.packetsReceived ?? 0
                        if jitterMs == nil, let jitter = inbound.jitter {
                            jitterMs = jitter * 1000.0
                        }
                    }
                }
            }
        }

        let lossRatio = MediaQoSSnapshot.computePacketLossRatio(
            packetsLost: totalLost,
            packetsReceived: totalReceived
        ) ?? remoteFractionLost
        let bitrateKbps: Double? = sawRtpStream ? Double(max(inboundBps, outboundBps)) / 1000.0 : nil

        return MumboLoopbackTelemetry(
            rttMs: rttMs,
            jitterMs: jitterMs,
            packetLossRatio: lossRatio,
            audioCodec: codecName,
            audioProfile: loopbackActiveProfile,
            bitrateKbps: bitrateKbps,
            connectionQuality: quality
        )
    }

    private func startLoopbackMeteringLoop() {
        loopbackMeterTask?.cancel()
        loopbackMeterTask = Task { [weak self] in
            var lastNs = mumboMonotonicNowNs()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.meteringInterval)
                guard !Task.isCancelled, let self, self.isLoopbackActive else { break }
                let nowNs = mumboMonotonicNowNs()
                let dt = max(0.001, Double(nowNs >= lastNs ? nowNs - lastNs : 0) / 1_000_000_000.0)
                lastNs = nowNs

                let rawLevel: Float
                switch self.loopbackMode {
                case .off:
                    rawLevel = 0.0
                case .local:
                    let loopLevels = LiveKitAudioRackBridge.shared.localLoopbackRingBuffer.meterLevels()
                    rawLevel = MumboAudioDSPHelpers.displayMeterLevel(rms: loopLevels.rms, peak: loopLevels.peak)
                case .server:
                    var maxRemoteLevel: Float = 0.0
                    if let subRoom = self.loopbackSubscriberRoom {
                        for remote in subRoom.remoteParticipants.values {
                            maxRemoteLevel = max(maxRemoteLevel, remote.audioLevel)
                        }
                    }
                    rawLevel = MumboAudioDSPHelpers.amplitudeToNormalizedDBFS(maxRemoteLevel)
                }

                let smoothed = self.loopbackLevelSmoother.update(
                    rawLevel: rawLevel,
                    deltaTimeSeconds: dt,
                    isHardMuted: self.isLoopbackOutputMuted
                )
                if smoothed.levelChanged || abs(self.loopbackAudioLevel - smoothed.level) >= 0.01 {
                    self.loopbackAudioLevel = smoothed.level
                    self.onTelemetryChange?()
                }
            }
        }
    }

    #if os(macOS) || os(iOS)
    private func startLocalLoopbackAudioEngine(useLiveKitCaptureTap: Bool) throws {
        stopLocalLoopbackAudioEngine()

        let engine = AVAudioEngine()
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        let sampleRate = outputFormat.sampleRate > 0 ? outputFormat.sampleRate : 48_000.0
        let channels = max(1, min(2, Int(outputFormat.channelCount > 0 ? outputFormat.channelCount : 1)))
        guard let renderFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw NSError(
                domain: "MumboLoopback",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create local loopback audio format."]
            )
        }

        let ringBuffer = LiveKitAudioRackBridge.shared.localLoopbackRingBuffer
        let atomics = localLoopbackRenderAtomics
        let scratch = LoopbackRenderScratch(maxChannels: channels)

        let sourceNode = AVAudioSourceNode(format: renderFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let count = min(channels, abl.count)
            guard count > 0, frameCount > 0 else { return noErr }
            for ch in 0..<count {
                if let ptr = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    scratch.channelPtrs[ch] = ptr
                } else {
                    scratch.channelPtrs[ch] = scratch.sentinel
                }
            }
            ringBuffer.read(
                into: scratch.channelPtrs,
                channelCount: count,
                frameCount: Int(frameCount),
                gain: atomics.gain(),
                muted: atomics.isMuted()
            )
            return noErr
        }

        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: renderFormat)

        var installedInputTap = false
        if !useLiveKitCaptureTap {
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            let inRate = max(8_000, Int(inputFormat.sampleRate > 0 ? inputFormat.sampleRate : sampleRate))
            let inChannels = max(1, min(2, Int(inputFormat.channelCount > 0 ? inputFormat.channelCount : 1)))
            let gate = LiveKitAudioRackBridge.shared.inputGate
            let tapBufferSize: AVAudioFrameCount = 512

            inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { buffer, _ in
                guard let channelData = buffer.floatChannelData else { return }
                let frames = Int(buffer.frameLength)
                guard frames > 0 else { return }
                let copyChannels = min(inChannels, Int(buffer.format.channelCount))
                gate.processInPlace(
                    channels: channelData,
                    channelCount: copyChannels,
                    frameCount: frames,
                    sampleRateHz: inRate,
                    sampleScale: 1.0
                )
                if !atomics.isMuted() {
                    ringBuffer.write(
                        channels: channelData,
                        channelCount: copyChannels,
                        frameCount: frames,
                        sampleScale: 1.0
                    )
                }
            }
            installedInputTap = true
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            if installedInputTap {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.detach(sourceNode)
            throw error
        }

        localLoopbackEngineHolder.install(
            engine: engine,
            sourceNode: sourceNode,
            hasInputTap: installedInputTap
        )
    }

    private func stopLocalLoopbackAudioEngine() {
        localLoopbackEngineHolder.stopAndDetach()
    }
    #endif

    // MARK: - Media QoS Sampling

    private func microphonePublishOptions(from config: AudioProcessingConfig) -> AudioPublishOptions {
        LiveKitAudioProfileMapper.makeMicrophonePublishOptions(
            from: config,
            policyCeilingBps: activePolicyCeilingBps,
            uplink: microphoneUplink,
            nowNs: mumboMonotonicNowNs()
        )
    }

    private func observeMicrophoneUplink(in room: Room) {
        guard audioProcessingConfig.supportsMicrophoneAdaptation else { return }
        // A hot capture track may still be sending silence. Only assess
        // feedback during periods when the local speech gate can transmit.
        let bridge = LiveKitAudioRackBridge.shared
        let input = bridge.inputLevelSnapshot()
        let talking = resolveLocalTalkingState(
            in: room,
            inputSnap: input,
            isProcessorActive: !bridge.isSafeModeEnabled && input.hasProcessedFrames
        )
        guard talking == .talking, room.connectionState == .connected, !isIdleHardwareMuted,
              let publication = room.localParticipant.audioTracks.first(where: { $0.source == .microphone }),
              !publication.isMuted, let stats = publication.track?.statistics,
              let outbound = stats.outboundRtpStream.first(where: { $0.kind == "audio" && $0.active != false }),
              let sent = outbound.packetsSent, let remoteID = outbound.remoteId,
              let remote = stats.remoteInboundRtpStream.first(where: { $0.id == remoteID }),
              remote.localId == nil || remote.localId == outbound.id,
              remote.kind == nil || remote.kind == "audio",
              let loss = remote.fractionLost, let rtt = remote.roundTripTime else {
            microphoneUplink.resetFeedback()
            return
        }
        let report = MicrophoneUplinkPolicy.Report(
            streamID: "\(publication.sid.stringValue)/\(outbound.id)",
            sent: sent,
            polledAtUs: outbound.timestamp,
            receivedAtUs: remote.timestamp,
            loss: loss,
            rttSeconds: rtt
        )
        let ceiling = LiveKitAudioProfileMapper.effectiveBitrateBps(
            for: audioProcessingConfig,
            policyCeilingBps: activePolicyCeilingBps
        )
        microphoneUplink.observe(report, ceiling: ceiling, nowNs: mumboMonotonicNowNs())
    }

    private func startQoSSamplingLoop() {
        stopQoSSamplingLoop()
        guard let room, case .connected = connectionState else { return }
        let generation = connectionGeneration
        _ = sampleAndStoreMediaQoS(in: room)
        qosSamplingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.qosSamplingInterval)
                guard !Task.isCancelled,
                      let self, self.connectionGeneration == generation,
                      let activeRoom = self.room,
                      case .connected = self.connectionState
                else {
                    break
                }
                self.observeMicrophoneUplink(in: activeRoom)
                _ = self.sampleAndStoreMediaQoS(in: activeRoom)
            }
        }
    }

    private func stopQoSSamplingLoop() {
        qosSamplingTask?.cancel()
        qosSamplingTask = nil
        currentMediaQoS = nil
        lastQoSSampleUptime = 0
    }

    private func sampleAndStoreMediaQoS(in room: Room) -> MediaQoSSnapshot {
        let quality = Self.mapConnectionQuality(room.localParticipant.connectionQuality)

        var outboundBps: UInt64 = 0
        var inboundBps: UInt64 = 0
        var sawRtpStream = false
        var totalLost: Int64 = 0
        var totalReceived: UInt64 = 0
        var remoteFractionLost: Double?
        var rttMs: Double?
        var jitterMs: Double?
        var codecName: String?
        var transportType: MediaTransportType = .unknown
        var iceState: MediaICEState = .unknown

        func inspectTransportAndCandidate(_ stats: TrackStatistics) {
            if iceState == .unknown, let state = stats.transportStats?.iceState {
                iceState = Self.mapICEState(state)
            }
            if transportType == .unknown, let localCandidate = stats.localIceCandidate {
                // Only pass coarse enums/protocol strings; never read IP, port, or URL fields.
                transportType = MediaQoSSnapshot.sanitizedTransportType(
                    candidateType: localCandidate.candidateType?.rawValue,
                    protocolName: localCandidate.protocol,
                    relayProtocol: localCandidate.relayProtocol?.rawValue
                )
            }
            if rttMs == nil {
                let selectedPairID = stats.transportStats?.selectedCandidatePairId
                let selectedPair = selectedPairID.flatMap { id in
                    stats.iceCandidatePair.first(where: { $0.id == id })
                } ?? stats.iceCandidatePair.first(where: { $0.nominated == true })
                    ?? stats.iceCandidatePair.first
                if let pairRTT = selectedPair?.currentRoundTripTime {
                    rttMs = pairRTT * 1000.0
                }
            }
            if codecName == nil, let mime = stats.codec.first?.mimeType, !mime.isEmpty {
                codecName = mime
            }
        }

        for publication in room.localParticipant.audioTracks {
            guard let stats = publication.track?.statistics else { continue }
            inspectTransportAndCandidate(stats)
            for out in stats.outboundRtpStream {
                sawRtpStream = true
                outboundBps += out.bps
            }
            if let remoteInbound = stats.remoteInboundRtpStream.first {
                if rttMs == nil, let rrtt = remoteInbound.roundTripTime {
                    rttMs = rrtt * 1000.0
                }
                if remoteFractionLost == nil, let frac = remoteInbound.fractionLost {
                    remoteFractionLost = frac
                }
            }
        }

        for remote in room.remoteParticipants.values {
            for publication in remote.audioTracks {
                guard let stats = publication.track?.statistics else { continue }
                inspectTransportAndCandidate(stats)
                for inbound in stats.inboundRtpStream {
                    sawRtpStream = true
                    inboundBps += inbound.bps
                    totalLost += max(Int64(0), inbound.packetsLost ?? 0)
                    totalReceived += inbound.packetsReceived ?? 0
                    if jitterMs == nil, let jitter = inbound.jitter {
                        jitterMs = jitter * 1000.0
                    }
                }
            }
        }

        let packetLossRatio = MediaQoSSnapshot.computePacketLossRatio(
            packetsLost: totalLost,
            packetsReceived: totalReceived
        ) ?? remoteFractionLost

        let bitrateKbps: Double? = sawRtpStream ? Double(inboundBps + outboundBps) / 1000.0 : nil
        let snapshot = MediaQoSSnapshot(
            connectionQuality: quality,
            rttMs: rttMs,
            jitterMs: jitterMs,
            packetLossRatio: packetLossRatio,
            bitrateKbps: bitrateKbps,
            audioCodec: codecName,
            transportType: transportType,
            iceState: iceState
        )
        currentMediaQoS = snapshot

        var nextVideoQoS: [String: VideoQoSSnapshot] = [:]
        for remote in room.remoteParticipants.values {
            for pub in remote.videoTracks {
                guard let stats = pub.track?.statistics else { continue }
                let inbound = stats.inboundRtpStream.first
                let codec = stats.codec.first?.mimeType
                let loss = MediaQoSSnapshot.computePacketLossRatio(
                    packetsLost: max(Int64(0), inbound?.packetsLost ?? 0),
                    packetsReceived: inbound?.packetsReceived ?? 0
                )
                let widthInt: Int? = inbound?.frameWidth.map { Int($0) }
                let heightInt: Int? = inbound?.frameHeight.map { Int($0) }
                let bitrateKbpsVal: Double? = inbound.map { Double($0.bps) / 1000.0 }
                let jitterMsVal: Double? = inbound?.jitter.map { $0 * 1000.0 }
                nextVideoQoS[pub.sid.stringValue] = VideoQoSSnapshot(
                    width: widthInt,
                    height: heightInt,
                    fps: inbound?.framesPerSecond,
                    bitrateKbps: bitrateKbpsVal,
                    packetLossRatio: loss,
                    jitterMs: jitterMsVal,
                    rttMs: rttMs,
                    codec: codec,
                    simulcastLayer: inbound?.mid
                )
            }
        }
        videoQoSSnapshotsByTrackID = nextVideoQoS

        lastQoSSampleUptime = DispatchTime.now().uptimeNanoseconds
        return snapshot
    }

    private static func mapConnectionQuality(_ quality: ConnectionQuality) -> MediaConnectionQuality {
        switch quality {
        case .excellent: return .excellent
        case .good: return .good
        case .poor: return .poor
        case .lost: return .lost
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    private static func mapICEState(_ state: IceTransportState) -> MediaICEState {
        switch state {
        case .new: return .new
        case .checking: return .checking
        case .connected: return .connected
        case .completed: return .completed
        case .disconnected: return .disconnected
        case .failed: return .failed
        case .closed: return .closed
        @unknown default: return .unknown
        }
    }

    // MARK: - Audio Devices & Route-Change Debounce

    private var effectiveSelectedOutputDeviceUID: String? {
        followsSystemDefaultOutput ? nil : selectedOutputDeviceID
    }

    private func syncOutputDeviceRouting() {
        let outputUID = effectiveSelectedOutputDeviceUID
        LiveKitAudioRackBridge.shared.setPreferredOutputDeviceUID(outputUID)
        systemOutputObserver.updateSelectedOutputDeviceUID(outputUID)
    }

    private func startObservingAudioDevices() {
        guard !isObservingAudioDevices else { return }
        isObservingAudioDevices = true
        let outputUID = effectiveSelectedOutputDeviceUID
        LiveKitAudioRackBridge.shared.setPreferredOutputDeviceUID(outputUID)
        systemOutputObserver.attach(selectedOutputDeviceUID: outputUID)
        AudioManager.shared.onDeviceUpdate = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioDeviceUpdate()
            }
        }
    }

    private func stopObservingAudioDevices() {
        isObservingAudioDevices = false
        systemOutputObserver.detach()
        AudioManager.shared.onDeviceUpdate = nil
        routeDebounceTask?.cancel()
        routeDebounceTask = nil
        routeChangeDebouncer.reset()
        lastKnownSelectedInputName = nil
        lastKnownSelectedOutputName = nil
    }

    private func currentRouteFingerprint() -> MumboAudioRouteFingerprint {
        let manager = AudioManager.shared
        #if os(macOS)
        let currentInputID = followsSystemDefaultInput
            ? (Self.queryMacOSDefaultDeviceUID(isInput: true) ?? manager.defaultInputDevice.deviceId)
            : (selectedInputDeviceID ?? manager.defaultInputDevice.deviceId)
        let currentOutputID = followsSystemDefaultOutput
            ? (Self.queryMacOSDefaultDeviceUID(isInput: false) ?? manager.defaultOutputDevice.deviceId)
            : (selectedOutputDeviceID ?? manager.defaultOutputDevice.deviceId)
        let inputAlive = followsSystemDefaultInput
            ? true
            : (Self.queryMacOSAudioDevices(isInput: true).contains { $0.id == currentInputID }
                || manager.inputDevices.contains { $0.deviceId == currentInputID })
        let outputAlive = followsSystemDefaultOutput
            ? true
            : (Self.queryMacOSAudioDevices(isInput: false).contains { $0.id == currentOutputID }
                || manager.outputDevices.contains { $0.deviceId == currentOutputID })
        let sampleRateHz = LiveKitAudioRackBridge.shared.inputLevelSnapshot().sampleRateHz
        let inputChannels = LiveKitAudioRackBridge.shared.inputLevelSnapshot().hasProcessedFrames ? 1 : 0
        let outputChannels = LiveKitAudioRackBridge.shared.outputLevelSnapshot().hasProcessedFrames ? 1 : 0
        return MumboAudioRouteFingerprint(
            selectedInputDeviceID: currentInputID,
            selectedOutputDeviceID: currentOutputID,
            isSelectedInputAlive: inputAlive,
            isSelectedOutputAlive: outputAlive,
            sampleRateHz: sampleRateHz,
            inputChannels: inputChannels,
            outputChannels: outputChannels
        )
        #elseif os(iOS)
        let session = AVAudioSession.sharedInstance()
        let currentInputID = session.currentRoute.inputs.first?.uid
        let currentOutputID = session.currentRoute.outputs.first?.uid
        return MumboAudioRouteFingerprint(
            selectedInputDeviceID: currentInputID,
            selectedOutputDeviceID: currentOutputID,
            isSelectedInputAlive: currentInputID != nil,
            isSelectedOutputAlive: currentOutputID != nil,
            sampleRateHz: Int(session.sampleRate.rounded()),
            inputChannels: session.inputNumberOfChannels,
            outputChannels: session.outputNumberOfChannels
        )
        #else
        return MumboAudioRouteFingerprint(
            selectedInputDeviceID: selectedInputDeviceID,
            selectedOutputDeviceID: selectedOutputDeviceID,
            isSelectedInputAlive: true,
            isSelectedOutputAlive: true,
            sampleRateHz: MumboPreferencesStore.lockedSampleRateHz,
            inputChannels: 1,
            outputChannels: 1
        )
        #endif
    }

    private func handleAudioDeviceUpdate() {
        // Capture next fingerprint comparing ONLY selected device IDs, liveness, sample rate, and channels.
        let nextFingerprint = currentRouteFingerprint()
        refreshAudioDeviceListsOnly()

        let decision = routeChangeDebouncer.ingest(nextFingerprint, nowUptimeNs: mumboMonotonicNowNs())
        applyRouteChangeDecision(decision)
    }

    private func applyRouteChangeDecision(_ decision: MumboAudioRouteChangeDecision) {
        switch decision {
        case .ignoredUnchanged:
            routeDebounceTask?.cancel()
            routeDebounceTask = nil
            onStateChange?()

        case let .debouncePending(deadlineUptimeNs):
            routeDebounceTask?.cancel()
            let now = mumboMonotonicNowNs()
            let waitNs = deadlineUptimeNs > now ? (deadlineUptimeNs - now) : 0
            routeDebounceTask = Task { @MainActor [weak self] in
                if waitNs > 0 {
                    try? await Task.sleep(nanoseconds: waitNs)
                }
                guard !Task.isCancelled, let self else { return }
                let polled = self.routeChangeDebouncer.poll(nowUptimeNs: mumboMonotonicNowNs())
                self.applyRouteChangeDecision(polled)
            }

        case let .fallbackToDefault(directions, _):
            routeDebounceTask?.cancel()
            routeDebounceTask = nil
            performRouteFallbackToSystemDefault(directions: directions)

        case .rebuildRequired:
            routeDebounceTask?.cancel()
            routeDebounceTask = nil
            refreshAudioDevices()
            routeChangeDebouncer.setBaseline(currentRouteFingerprint())
            onStateChange?()
        }
    }

    #if os(iOS)
    private func handleIOSOldDeviceUnavailable(
        previousInputs: [MumboAudioRoutePortDescriptor],
        previousOutputs: [MumboAudioRoutePortDescriptor]
    ) {
        let currentRoute = AVAudioSession.sharedInstance().currentRoute
        let currentInputs = currentRoute.inputs.map {
            MumboAudioRoutePortDescriptor(id: $0.uid, name: $0.portName)
        }
        let currentOutputs = currentRoute.outputs.map {
            MumboAudioRoutePortDescriptor(id: $0.uid, name: $0.portName)
        }
        let delta = MumboAudioRouteChangeDebouncer.detectDisconnectedRoutePorts(
            previousInputs: previousInputs,
            currentInputs: currentInputs,
            previousOutputs: previousOutputs,
            currentOutputs: currentOutputs
        )
        guard !delta.isEmpty else {
            handleAudioDeviceUpdate()
            return
        }
        routeDebounceTask?.cancel()
        routeDebounceTask = nil
        performRouteFallbackToSystemDefault(
            directions: delta.directions,
            deviceNameOverrides: delta.disconnectedDeviceNames
        )
    }
    #endif

    private func performRouteFallbackToSystemDefault(
        directions: Set<MumboAudioDirection>,
        deviceNameOverrides: [MumboAudioDirection: String] = [:]
    ) {
        var names: [MumboAudioDirection: String] = [:]
        if directions.contains(.input) {
            if let override = deviceNameOverrides[.input], !override.isEmpty {
                names[.input] = override
            } else if let name = lastKnownSelectedInputName, !name.isEmpty {
                names[.input] = name
            }
        }
        if directions.contains(.output) {
            if let override = deviceNameOverrides[.output], !override.isEmpty {
                names[.output] = override
            } else if let name = lastKnownSelectedOutputName, !name.isEmpty {
                names[.output] = name
            }
        }

        let manager = AudioManager.shared
        if directions.contains(.input) {
            followsSystemDefaultInput = true
            selectedInputDeviceID = nil
            #if os(macOS)
            manager.inputDevice = manager.defaultInputDevice
            #endif
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(nil)
            #endif
        }
        if directions.contains(.output) {
            followsSystemDefaultOutput = true
            selectedOutputDeviceID = nil
            #if os(macOS)
            manager.outputDevice = manager.defaultOutputDevice
            #endif
        }
        refreshAudioDevices()
        routeChangeDebouncer.setBaseline(currentRouteFingerprint())
        let message = MumboAudioRouteChangeDebouncer.fallbackToastMessage(
            directions: directions,
            deviceNames: names
        )
        onAudioRouteFallback?(message)
        onStateChange?()
    }

    private func refreshAudioDeviceListsOnly() {
        #if os(macOS)
        let coreAudioInputs = Self.queryMacOSAudioDevices(isInput: true)
        if !coreAudioInputs.isEmpty {
            inputDevices = coreAudioInputs
        } else {
            let manager = AudioManager.shared
            inputDevices = manager.inputDevices.map {
                let channels = Self.queryInputDeviceChannelCount(deviceUID: $0.deviceId) ?? 2
                return MumboAudioDevice(
                    id: $0.deviceId,
                    name: $0.name,
                    isDefault: $0.isDefault,
                    channelCount: channels
                )
            }
        }

        let coreAudioOutputs = Self.queryMacOSAudioDevices(isInput: false)
        if !coreAudioOutputs.isEmpty {
            outputDevices = coreAudioOutputs
        } else {
            let manager = AudioManager.shared
            outputDevices = manager.outputDevices.map {
                MumboAudioDevice(id: $0.deviceId, name: $0.name, isDefault: $0.isDefault)
            }
        }
        #else
        let manager = AudioManager.shared
        inputDevices = manager.inputDevices.map {
            let channels = Self.queryInputDeviceChannelCount(deviceUID: $0.deviceId) ?? 2
            return MumboAudioDevice(
                id: $0.deviceId,
                name: $0.name,
                isDefault: $0.isDefault,
                channelCount: channels
            )
        }
        outputDevices = manager.outputDevices.map {
            MumboAudioDevice(id: $0.deviceId, name: $0.name, isDefault: $0.isDefault)
        }
        #endif
    }

    public func refreshAudioDevices() {
        audioDeviceRefreshCount += 1
        let manager = AudioManager.shared
        refreshAudioDeviceListsOnly()

        if followsSystemDefaultInput {
            selectedInputDeviceID = nil
            #if os(macOS)
            if !manager.inputDevice.isDefault {
                manager.inputDevice = manager.defaultInputDevice
            }
            #endif
            #if os(macOS) || os(iOS)
            localMonitorDriver?.setPreferredInputDeviceUID(nil)
            #endif
        } else {
            #if os(macOS)
            let resolvedInput = MumboAudioDevice.resolveSelectedDeviceID(selectedInputDeviceID, in: inputDevices)
            if resolvedInput == nil {
                followsSystemDefaultInput = true
                selectedInputDeviceID = nil
                manager.inputDevice = manager.defaultInputDevice
                localMonitorDriver?.setPreferredInputDeviceUID(nil)
            } else {
                selectedInputDeviceID = resolvedInput
            }
            #endif
        }

        if followsSystemDefaultOutput {
            selectedOutputDeviceID = nil
            #if os(macOS)
            if !manager.outputDevice.isDefault {
                manager.outputDevice = manager.defaultOutputDevice
            }
            #endif
        } else {
            #if os(macOS)
            let resolvedOutput = MumboAudioDevice.resolveSelectedDeviceID(selectedOutputDeviceID, in: outputDevices)
            if resolvedOutput == nil {
                followsSystemDefaultOutput = true
                selectedOutputDeviceID = nil
                manager.outputDevice = manager.defaultOutputDevice
            } else {
                selectedOutputDeviceID = resolvedOutput
            }
            #endif
        }

        lastKnownSelectedInputName = MumboAudioDevice.resolveEffectiveDevice(
            selectedID: selectedInputDeviceID,
            in: inputDevices
        )?.name
        lastKnownSelectedOutputName = MumboAudioDevice.resolveEffectiveDevice(
            selectedID: selectedOutputDeviceID,
            in: outputDevices
        )?.name
        syncInputChannelMappingToBridge()
        syncOutputDeviceRouting()
    }

    #if os(macOS)
    private static func queryMacOSDefaultDeviceUID(isInput: Bool) -> String? {
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return queryMacOSDeviceUID(deviceID: deviceID)
    }

    private static func queryMacOSDeviceUID(deviceID: AudioDeviceID) -> String? {
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uidRef) == noErr,
              let uid = uidRef?.takeRetainedValue() as String?,
              !uid.isEmpty else {
            return nil
        }
        return uid
    }

    private static func queryMacOSDeviceName(deviceID: AudioDeviceID) -> String? {
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, &nameRef) == noErr,
              let name = nameRef?.takeRetainedValue() as String?,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return name
    }

    private static func queryMacOSDeviceChannelCount(deviceID: AudioDeviceID, isInput: Bool) -> Int {
        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &streamSize) == noErr,
              streamSize > 0 else {
            return 0
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(streamSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &streamAddress, 0, nil, &streamSize, rawBuffer) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(rawBuffer.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func queryMacOSAudioDevices(isInput: Bool) -> [MumboAudioDevice] {
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0,
            nil,
            &defaultSize,
            &defaultDeviceID
        )

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var devices: [MumboAudioDevice] = []
        var seenUIDs: Set<String> = []
        for deviceID in deviceIDs {
            let channels = queryMacOSDeviceChannelCount(deviceID: deviceID, isInput: isInput)
            guard channels > 0,
                  let uid = queryMacOSDeviceUID(deviceID: deviceID),
                  uid != MumboAudioDevice.systemDefaultID,
                  seenUIDs.insert(uid).inserted else {
                continue
            }
            let name = queryMacOSDeviceName(deviceID: deviceID) ?? uid
            devices.append(
                MumboAudioDevice(
                    id: uid,
                    name: name,
                    isDefault: deviceID == defaultDeviceID,
                    channelCount: isInput ? channels : 2
                )
            )
        }
        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault && !rhs.isDefault
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
    #endif

    private static func queryInputDeviceChannelCount(deviceUID: String) -> Int? {
        #if os(macOS)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return nil
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        for deviceID in deviceIDs {
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uidRef) == noErr,
                  let uid = uidRef?.takeRetainedValue() as String?,
                  uid == deviceUID else {
                continue
            }

            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else {
                return nil
            }
            let rawBuffer = UnsafeMutableRawPointer.allocate(
                byteCount: Int(streamSize),
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            defer { rawBuffer.deallocate() }
            guard AudioObjectGetPropertyData(deviceID, &streamAddress, 0, nil, &streamSize, rawBuffer) == noErr else {
                return nil
            }
            let abl = UnsafeMutableAudioBufferListPointer(rawBuffer.assumingMemoryBound(to: AudioBufferList.self))
            let totalChannels = abl.reduce(0) { $0 + Int($1.mNumberChannels) }
            return totalChannels > 0 ? totalChannels : nil
        }
        return nil
        #else
        return nil
        #endif
    }

    // MARK: - Audio Metering

    private func resetMeteringState() {
        localLevelSmoother.reset()
        localInputMonitorSmoother.reset()
        remoteLevelSmoothers.removeAll()
        lastMeterPollUptimeNs = 0
        remoteMixSilenceSeconds = 0.0
    }

    private func startMeteringLoop() {
        stopLocalMonitorMeteringLoop()
        stopMeteringLoop()
        lastMeterPollUptimeNs = mumboMonotonicNowNs()
        meteringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.meteringInterval)
                guard !Task.isCancelled, let self, let room = self.room else { break }
                self.pollAudioLevels(in: room)
            }
        }
    }

    private func stopMeteringLoop() {
        meteringTask?.cancel()
        meteringTask = nil
        resetMeteringState()
    }

    // MARK: - Local Monitor Metering (Zero Network Uplink)

    private func handleAudioSessionModeChanged(_ mode: MumboAudioSessionCategoryMode) {
        switch mode {
        case .localMonitor:
            guard room == nil else {
                stopLocalMonitorMeteringLoop()
                return
            }
            startObservingAudioDevices()
            refreshAudioDevices()
            startLocalMonitorMeteringLoop()
        case .activeVoiceCall:
            stopLocalMonitorMeteringLoop()
        case .idleAmbient:
            stopLocalMonitorMeteringLoop()
            localLevelSmoother.reset()
            localInputMonitorSmoother.reset()
            if room == nil {
                stopObservingAudioDevices()
                var changed = false
                if localAudioLevel != 0.0 {
                    localAudioLevel = 0.0
                    changed = true
                }
                if localInputMonitorLevel != 0.0 {
                    localInputMonitorLevel = 0.0
                    changed = true
                }
                if changed {
                    onTelemetryChange?()
                }
            }
        }
    }

    private func startLocalMonitorMeteringLoop() {
        stopLocalMonitorMeteringLoop()
        #if os(macOS) || os(iOS)
        guard localMonitorDriver != nil else { return }
        lastLocalMonitorPollUptimeNs = mumboMonotonicNowNs()
        localMonitorMeteringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.meteringInterval)
                guard !Task.isCancelled, let self else { break }
                guard self.room == nil,
                      self.audioSessionCoordinator.currentMode == .localMonitor,
                      let driver = self.localMonitorDriver else {
                    break
                }
                self.pollLocalMonitorLevel(from: driver)
            }
        }
        #endif
    }

    private func stopLocalMonitorMeteringLoop() {
        localMonitorMeteringTask?.cancel()
        localMonitorMeteringTask = nil
        lastLocalMonitorPollUptimeNs = 0
    }

    #if os(macOS) || os(iOS)
    private func pollLocalMonitorLevel(from driver: LocalMonitorAudioEngineDriver) {
        let nowNs = mumboMonotonicNowNs()
        let deltaTime: TimeInterval
        if lastLocalMonitorPollUptimeNs > 0 && nowNs > lastLocalMonitorPollUptimeNs {
            deltaTime = min(0.25, max(0.005, Double(nowNs - lastLocalMonitorPollUptimeNs) / 1_000_000_000.0))
        } else {
            deltaTime = 0.033
        }
        lastLocalMonitorPollUptimeNs = nowNs

        let snap = driver.levelSnapshot()
        let rawLocal = snap.hasFrames
            ? MumboAudioDSPHelpers.displayMeterLevel(rms: snap.rms, peak: snap.peak)
            : 0.0
        let result = localLevelSmoother.update(
            rawLevel: rawLocal,
            deltaTimeSeconds: deltaTime,
            isHardMuted: false,
            externalSpeaking: false,
            gateOpen: false
        )
        let monitorResult = localInputMonitorSmoother.update(
            rawLevel: rawLocal,
            deltaTimeSeconds: deltaTime,
            isHardMuted: false,
            externalSpeaking: false,
            gateOpen: false
        )
        let localChanged = result.levelChanged || abs(localAudioLevel - result.level) >= 0.005
        let monitorChanged = monitorResult.levelChanged || abs(localInputMonitorLevel - monitorResult.level) >= 0.005
        if localChanged || monitorChanged {
            if localChanged {
                localAudioLevel = result.level
            }
            if monitorChanged {
                localInputMonitorLevel = monitorResult.level
            }
            onTelemetryChange?()
        }
    }
    #endif

    private func resolveLocalTalkingState(
        in room: Room,
        inputSnap: MumboAudioLevelSnapshot,
        isProcessorActive: Bool
    ) -> MumboTalkingState {
        MumboLocalTalkingStateResolver.resolve(
            mediaPlaneState: mediaPlaneState,
            isMicrophoneEnabled: room.localParticipant.isMicrophoneEnabled(),
            isChannelUplinkPaused: isChannelUplinkPaused,
            loopbackMode: loopbackMode,
            isLocallyMuted: isMuted,
            isLocallyDeafened: isDeafened,
            isServerMuted: isServerMuted,
            isServerDeafened: isServerDeafened,
            transmitMode: currentTransmitMode,
            isPTTActive: isPTTActive,
            isProcessorActive: isProcessorActive,
            isGateOpen: inputSnap.isGateOpen
        )
    }

    private func pollAudioLevels(in room: Room) {
        let nowNs = mumboMonotonicNowNs()
        let deltaTime: TimeInterval
        if lastMeterPollUptimeNs > 0 && nowNs > lastMeterPollUptimeNs {
            deltaTime = min(0.25, max(0.005, Double(nowNs - lastMeterPollUptimeNs) / 1_000_000_000.0))
        } else {
            deltaTime = 0.033
        }
        lastMeterPollUptimeNs = nowNs

        let localHardMuted = isLocalInputSuppressed || isChannelUplinkPaused
        let bridge = LiveKitAudioRackBridge.shared
        let inputSnap = bridge.inputLevelSnapshot()
        let monitorSnap = bridge.inputMonitorLevelSnapshot()
        let useProcessorInput = !bridge.isSafeModeEnabled && inputSnap.hasProcessedFrames
        let rawLocal: Float
        if localHardMuted {
            rawLocal = 0.0
        } else if useProcessorInput {
            rawLocal = MumboAudioDSPHelpers.displayMeterLevel(rms: inputSnap.rms, peak: inputSnap.peak)
        } else {
            rawLocal = MumboAudioDSPHelpers.amplitudeToNormalizedDBFS(room.localParticipant.audioLevel)
        }

        // Pre-mute local input monitor stays live while capture callbacks flow, even when muted;
        // honestly decays to 0.0 when hardware capture is intentionally stopped.
        let rawMonitor: Float
        if !isLocalInputCaptureActive {
            rawMonitor = 0.0
        } else if useProcessorInput {
            rawMonitor = MumboAudioDSPHelpers.displayMeterLevel(rms: monitorSnap.rms, peak: monitorSnap.peak)
        } else if !localHardMuted {
            rawMonitor = MumboAudioDSPHelpers.amplitudeToNormalizedDBFS(room.localParticipant.audioLevel)
        } else {
            rawMonitor = 0.0
        }

        // Preserve pre-VAD live input meter level for calibration UIs; gate talkingState strictly post-VAD.
        let localResult = localLevelSmoother.update(
            rawLevel: rawLocal,
            deltaTimeSeconds: deltaTime,
            isHardMuted: localHardMuted,
            externalSpeaking: false,
            gateOpen: false
        )
        let monitorResult = localInputMonitorSmoother.update(
            rawLevel: rawMonitor,
            deltaTimeSeconds: deltaTime,
            isHardMuted: false,
            externalSpeaking: false,
            gateOpen: false
        )
        let localTalkingState = resolveLocalTalkingState(
            in: room,
            inputSnap: inputSnap,
            isProcessorActive: useProcessorInput
        )

        var changed = false
        var talkingChanged = false
        if localResult.levelChanged || (localHardMuted && localAudioLevel != 0.0) {
            localAudioLevel = localHardMuted ? 0.0 : localResult.level
            changed = true
        }
        if monitorResult.levelChanged || (rawMonitor == 0.0 && monitorResult.level == 0.0 && localInputMonitorLevel != 0.0) {
            localInputMonitorLevel = monitorResult.level
            changed = true
        }

        let outputSnap = bridge.outputLevelSnapshot()
        let isMixProcessorActive = !bridge.isSafeModeEnabled
            && outputSnap.hasProcessedFrames
            && !isDeafened
            && !isServerDeafened
        let mixOutputLevel: Float = isMixProcessorActive
            ? MumboAudioDSPHelpers.displayMeterLevel(rms: outputSnap.rms, peak: outputSnap.peak)
            : 0.0
        if isMixProcessorActive && mixOutputLevel < MumboAudioLevelBallistics.remote.silenceEpsilon {
            remoteMixSilenceSeconds = min(10.0, remoteMixSilenceSeconds + deltaTime)
        } else {
            remoteMixSilenceSeconds = 0.0
        }

        var eligibleRemoteIDs: [String] = []
        var hasZeroVolumeUnmutedRemote = false
        for entry in participants where !entry.isSelf && !isActiveMixerParticipant(entry.id) {
            let remoteRef = room.remoteParticipants.values.first(where: { $0.identity?.stringValue == entry.id })
            let hasSubRawAudio = remoteRef?.trackPublications.values.contains(where: {
                $0.kind == .audio && $0.isSubscribed && !Self.isStreamAudioPublication($0, on: remoteRef!, mixerIdentity: downlinkAudioRouting.mixerIdentity)
            }) ?? false
            guard LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                for: entry.id,
                hasSubscribedAudioTrack: hasSubRawAudio,
                routing: downlinkAudioRouting
            ) else {
                continue
            }
            let hardMuted = entry.isMuted || entry.isServerMuted || entry.isServerDeafened
            if !hardMuted && !entry.isLocalMuted {
                if entry.localVolume > 0.01 {
                    eligibleRemoteIDs.append(entry.id)
                } else {
                    hasZeroVolumeUnmutedRemote = true
                }
            }
        }
        let singleEligibleRemoteID: String? = (eligibleRemoteIDs.count == 1 && !hasZeroVolumeUnmutedRemote)
            ? eligibleRemoteIDs.first
            : nil
        let canExtinguishFromMixSilence = !hasZeroVolumeUnmutedRemote && !eligibleRemoteIDs.isEmpty

        let localID = room.localParticipant.identity?.stringValue
        var activeRemoteIDs = Set<String>()
        var updated = participants
        for idx in updated.indices {
            if updated[idx].id == localID {
                let nextState: MumboTalkingState = localTalkingState
                let nextLevel: Float = localHardMuted ? 0.0 : localResult.level
                if updated[idx].talkingState != nextState
                    || abs(updated[idx].audioLevel - nextLevel) >= MumboAudioLevelBallistics.local.publishEpsilon
                    || (nextLevel == 0.0 && updated[idx].audioLevel != 0.0) {
                    if updated[idx].talkingState != nextState {
                        talkingChanged = true
                    }
                    updated[idx].talkingState = nextState
                    updated[idx].audioLevel = nextLevel
                    changed = true
                }
            } else if let remote = room.remoteParticipants.values.first(where: { $0.identity?.stringValue == updated[idx].id }) {
                let remoteID = updated[idx].id
                activeRemoteIDs.insert(remoteID)
                let remoteHardMuted = updated[idx].isMuted || updated[idx].isServerMuted || updated[idx].isServerDeafened
                let hasSubRawAudio = remote.trackPublications.values.contains(where: {
                    $0.kind == .audio && $0.isSubscribed && !Self.isStreamAudioPublication($0, on: remote, mixerIdentity: downlinkAudioRouting.mixerIdentity)
                })
                let nextState: MumboTalkingState
                let nextLevel: Float
                let levelChanged: Bool

                if LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                    for: remoteID,
                    hasSubscribedAudioTrack: hasSubRawAudio,
                    routing: downlinkAudioRouting
                ) {
                    let fused = MumboAudioLevelSmoother.fuseRemoteInput(
                        activeSpeakerFlag: remote.isSpeaking,
                        remoteAudioLevel: remote.audioLevel,
                        mixOutputLevel: mixOutputLevel,
                        isMixProcessorActive: isMixProcessorActive,
                        isSingleEligibleRemote: remoteID == singleEligibleRemoteID,
                        mixSilenceSeconds: remoteMixSilenceSeconds,
                        canExtinguishFromMixSilence: canExtinguishFromMixSilence,
                        holdSeconds: MumboAudioLevelBallistics.remote.talkingHoldSeconds,
                        isHardMuted: remoteHardMuted
                    )

                    var smoother = remoteLevelSmoothers[remoteID] ?? MumboAudioLevelSmoother(ballistics: .remote)
                    let result = smoother.update(
                        rawLevel: fused.rawLevel,
                        deltaTimeSeconds: deltaTime,
                        isHardMuted: remoteHardMuted,
                        externalSpeaking: fused.externalSpeaking
                    )
                    remoteLevelSmoothers[remoteID] = smoother
                    nextState = remoteHardMuted ? .passive : (result.isTalking ? .talking : .passive)
                    nextLevel = remoteHardMuted ? 0.0 : result.level
                    levelChanged = result.levelChanged
                } else {
                    // Mixed-mode unsubscribed speaker: drive speaking avatar strictly from SFU active-speaker state.
                    remoteLevelSmoothers.removeValue(forKey: remoteID)
                    let isSpeaking = !remoteHardMuted && remote.isSpeaking
                    nextState = isSpeaking ? .talking : .passive
                    nextLevel = isSpeaking ? 0.65 : 0.0
                    levelChanged = abs(updated[idx].audioLevel - nextLevel) >= 0.01
                }

                if updated[idx].talkingState != nextState
                    || levelChanged
                    || (nextLevel == 0.0 && updated[idx].audioLevel != 0.0) {
                    if updated[idx].talkingState != nextState {
                        talkingChanged = true
                    }
                    updated[idx].talkingState = nextState
                    updated[idx].audioLevel = nextLevel
                    changed = true
                }
            }
        }

        if remoteLevelSmoothers.count != activeRemoteIDs.count {
            remoteLevelSmoothers = remoteLevelSmoothers.filter { activeRemoteIDs.contains($0.key) }
        }

        if changed {
            participants = updated
            if talkingChanged {
                updateDuckingAndPlayoutVolumes(in: room)
            }
            onTelemetryChange?()
        }
    }

    // MARK: - Participant & Audio Sync

    fileprivate func handleRoomDidUpdateParticipants(sourceRoom: Room?) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        rebuildParticipants()
        updateDuckingAndPlayoutVolumes(in: room)
    }

    fileprivate func handleRoomDidPublishRemoteTrack(
        sourceRoom: Room?,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let remoteID = participant.identity?.stringValue
        if publication.kind == .audio && !publication.isSubscribed {
            let isStreamAudio = Self.isStreamAudioPublication(
                publication,
                on: participant,
                mixerIdentity: downlinkAudioRouting.mixerIdentity
            )
            let shouldSubscribe = LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: remoteID,
                publicationName: publication.name,
                isStreamAudio: isStreamAudio,
                routing: downlinkAudioRouting
            )
            if shouldSubscribe {
                Task { @MainActor [weak self, weak sourceRoom] in
                    try? await publication.set(subscribed: true)
                    guard let self, let activeRoom = self.room, let sourceRoom, sourceRoom === activeRoom else { return }
                    self.rebuildParticipants()
                    self.updateDuckingAndPlayoutVolumes(in: activeRoom)
                }
                return
            }
        }
        if !isActiveMixerParticipant(remoteID) {
            rebuildParticipants()
            updateDuckingAndPlayoutVolumes(in: room)
        }
    }

    fileprivate func handleRoomDidSubscribeRemoteTrack(
        sourceRoom: Room?,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let remoteID = participant.identity?.stringValue ?? ""
        if publication.kind == .audio {
            let routing = downlinkAudioRouting
            let isStreamAudio = Self.isStreamAudioPublication(
                publication,
                on: participant,
                mixerIdentity: routing.mixerIdentity
            )
            let shouldSub = LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: remoteID.isEmpty ? nil : remoteID,
                publicationName: publication.name,
                isStreamAudio: isStreamAudio,
                routing: routing
            )
            if !shouldSub {
                if let audioTrack = publication.track as? RemoteAudioTrack {
                    enqueueRemoteVolumeUpdates([(audioTrack, 0.0)])
                }
                Task {
                    try? await publication.set(subscribed: false)
                }
                return
            }
        }
        if isActiveMixerParticipant(remoteID) {
            if publication.kind == .audio && publication.name == downlinkAudioRouting.mixTrackName {
                applyAllRemoteAudioPlayoutVolumes(in: room)
                onDownlinkAudioMixEvent?(.mixTrackSubscribed(trackName: publication.name))
            }
            return
        }
        if publication.kind == .audio,
           !remoteID.isEmpty,
           !Self.isStreamAudioPublication(publication, on: participant, mixerIdentity: downlinkAudioRouting.mixerIdentity) {
            onDownlinkAudioMixEvent?(.rawTrackSubscribed(identity: remoteID))
        }
        rebuildParticipants()
        updateDuckingAndPlayoutVolumes(in: room)
    }

    fileprivate func handleRoomDidUnpublishRemoteTrack(
        sourceRoom: Room?,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication
    ) {
        handleRoomRemoteTrackRemovedOrUnsubscribed(
            sourceRoom: sourceRoom,
            participant: participant,
            publication: publication,
            isUnpublish: true
        )
    }

    fileprivate func handleRoomDidUnsubscribeRemoteTrack(
        sourceRoom: Room?,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication
    ) {
        handleRoomRemoteTrackRemovedOrUnsubscribed(
            sourceRoom: sourceRoom,
            participant: participant,
            publication: publication,
            isUnpublish: false
        )
    }

    private func handleRoomRemoteTrackRemovedOrUnsubscribed(
        sourceRoom: Room?,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication,
        isUnpublish: Bool
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let remoteID = participant.identity?.stringValue ?? ""
        let hasSubscribedReplacement = isUnpublish
            && isActiveMixerParticipant(remoteID)
            && publication.kind == .audio
            && participant.trackPublications.values.contains { other in
                other.kind == .audio
                    && other.name == publication.name
                    && other.sid != publication.sid
                    && other.isSubscribed
            }
        let shouldEmit = LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
            isUnpublish: isUnpublish,
            isCurrentlySubscribed: publication.isSubscribed,
            hasSubscribedReplacementTrack: hasSubscribedReplacement
        )
        if isActiveMixerParticipant(remoteID) {
            if shouldEmit && publication.kind == .audio && publication.name == downlinkAudioRouting.mixTrackName {
                onDownlinkAudioMixEvent?(.mixTrackUnsubscribed(trackName: publication.name))
            }
            return
        }
        if shouldEmit,
           publication.kind == .audio,
           !remoteID.isEmpty,
           !Self.isStreamAudioPublication(publication, on: participant, mixerIdentity: downlinkAudioRouting.mixerIdentity) {
            onDownlinkAudioMixEvent?(.rawTrackUnsubscribed(identity: remoteID))
        }
        rebuildParticipants()
        updateDuckingAndPlayoutVolumes(in: room)
    }

    fileprivate func handleRoomDidReceiveData(
        _ data: Data,
        topic: String,
        sourceRoom: Room?,
        senderIdentity: String?,
        senderName: String?
    ) {
        guard topic == Self.chatTopic, let room, let sourceRoom, sourceRoom === room else { return }
        guard let message = MumboChatMessage.decodeRemote(
            data: data,
            senderIdentity: senderIdentity,
            senderName: senderName,
            activeChannelID: activeChannelID,
            localIdentity: room.localParticipant.identity?.stringValue,
            decoder: decoder
        ) else {
            return
        }
        onChatMessageReceived?(message)
    }

    fileprivate func handleRoomDidUpdateConnectionQuality(
        sourceRoom: Room?,
        participant: Participant,
        quality: ConnectionQuality
    ) {
        guard let room, let sourceRoom, sourceRoom === room,
              case .connected = connectionState,
              participant === room.localParticipant
        else {
            return
        }
        let mapped = Self.mapConnectionQuality(quality)
        if let existing = currentMediaQoS {
            currentMediaQoS = MediaQoSSnapshot(
                connectionQuality: mapped,
                rttMs: existing.rttMs,
                jitterMs: existing.jitterMs,
                packetLossRatio: existing.packetLossRatio,
                bitrateKbps: existing.bitrateKbps,
                audioCodec: existing.audioCodec,
                transportType: existing.transportType,
                iceState: existing.iceState
            )
        } else {
            currentMediaQoS = MediaQoSSnapshot(connectionQuality: mapped)
        }
    }

    fileprivate func handleRoomDidUpdateE2EEState(
        sourceRoom: Room?,
        publication: TrackPublication,
        state: E2EEState
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let trackSID = publication.sid.stringValue
        switch state {
        case .new:
            break
        case .ok:
            e2eeState = .active
        case .key_ratcheted:
            e2eeEpoch &+= 1
            e2eeState = .active
            onE2EEKeyRotation?(
                MumboE2EEKeyRotationEvent(
                    keyIndex: e2eeKeyIndex,
                    epoch: e2eeEpoch,
                    mode: e2eeConfiguration.mode,
                    participantIdentity: nil
                )
            )
        case .missing_key:
            e2eeState = .keyMismatch
            onE2EEDecryptionFailure?(
                MumboE2EEDecryptionFailureEvent(
                    participantIdentity: nil,
                    trackSID: trackSID,
                    source: .media,
                    reason: "missing_key"
                )
            )
        case .decryption_failed:
            e2eeState = .keyMismatch
            onE2EEDecryptionFailure?(
                MumboE2EEDecryptionFailureEvent(
                    participantIdentity: nil,
                    trackSID: trackSID,
                    source: .media,
                    reason: "decryption_failed"
                )
            )
        case .encryption_failed:
            e2eeState = .error
            onE2EEDecryptionFailure?(
                MumboE2EEDecryptionFailureEvent(
                    participantIdentity: nil,
                    trackSID: trackSID,
                    source: .media,
                    reason: "encryption_failed"
                )
            )
        case .internal_error:
            e2eeState = .error
            onE2EEDecryptionFailure?(
                MumboE2EEDecryptionFailureEvent(
                    participantIdentity: nil,
                    trackSID: trackSID,
                    source: .media,
                    reason: "internal_error"
                )
            )
        @unknown default:
            e2eeState = .error
        }
    }

    fileprivate func handleRoomDidFailToDecryptData(sourceRoom: Room?) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        e2eeState = .keyMismatch
        onE2EEDecryptionFailure?(
            MumboE2EEDecryptionFailureEvent(
                participantIdentity: nil,
                trackSID: nil,
                source: .dataChannel,
                reason: "data_decryption_failed"
            )
        )
    }

    private func applyLocalServerModeration(from permissions: ParticipantPermissions) {
        let nextServerDeafened = !permissions.canSubscribe
        let nextServerMuted = !permissions.canPublish || nextServerDeafened
        isServerDeafened = nextServerDeafened
        isServerMuted = nextServerMuted
        if nextServerDeafened {
            isDeafened = true
            isMuted = true
            localAudioLevel = 0.0
            localLevelSmoother.reset()
            LiveKitAudioRackBridge.shared.inputGate.setDeafened(true)
            LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(true)
        } else if nextServerMuted {
            isMuted = true
            localAudioLevel = 0.0
            localLevelSmoother.reset()
            LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(true)
        }
        syncAppMuteToHardware()
    }

    fileprivate func handleRoomDidUpdatePermissions(
        sourceRoom: Room?,
        participant: Participant,
        permissions: ParticipantPermissions
    ) {
        guard let room, let sourceRoom, sourceRoom === room else {
            return
        }
        guard participant === room.localParticipant else {
            rebuildParticipants()
            return
        }
        let prevServerMuted = isServerMuted
        let prevServerDeafened = isServerDeafened
        sfuChannelMediaACL = Self.channelMediaACL(from: permissions)
        applyLocalServerModeration(from: permissions)
        if isServerMuted || isServerDeafened || prevServerMuted != isServerMuted || prevServerDeafened != isServerDeafened {
            applyAllRemoteAudioPlayoutVolumes(in: room)
            if isServerMuted || isServerDeafened {
                let expectedRoom = room
                Task { [weak self] in
                    guard let self, self.room === expectedRoom else { return }
                    _ = try? await expectedRoom.localParticipant.setMicrophone(enabled: false)
                }
            }
        }
        enforceActiveMediaACL()
        rebuildParticipants()
        onMediaStateChange?()
    }

    fileprivate func handleRoomDidUpdateIsRecording(sourceRoom: Room?, isRecording: Bool) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        setRecordingState(isRecording)
    }

    private func setRecordingState(_ next: Bool) {
        guard isRecording != next else { return }
        isRecording = next
        onRecordingStateChange?(next)
        onStateChange?()
    }

    fileprivate func handleRoomDidDisconnect(sourceRoom: Room?, error: LiveKitError?) {
        // Generation isolation: ignore disconnect callbacks from superseded rooms.
        guard let room, let sourceRoom, sourceRoom === room else { return }
        connectionGeneration &+= 1
        microphoneUplink = MicrophoneUplinkPolicy()
        let expectedGeneration = connectionGeneration
        audioEngineLifecycle.beginGeneration(expectedGeneration)
        audioEngineLifecycle.scheduleDisable(generation: expectedGeneration, reason: "remote_disconnect")
        cancelDataTrackSubscriptions()
        for track in localDataTracksByName.values {
            track.unpublish()
        }
        localDataTracksByName.removeAll()
        detachNoiseCancellationProcessor()
        LiveKitAudioRackBridge.shared.detachProcessors()
        stopHealthWatchdog()
        stopObservingRouteChanges()
        stopObservingHardwareInputMuteChanges()
        hardwareMuteSync.setCallActive(false, effectiveMuted: isEffectiveInputMuted)
        LiveKitAudioRackBridge.shared.inputGate.setSelfMuted(true)
        audioSessionCoordinator.release(.activeCall)
        stopQoSSamplingLoop()
        stopMeteringLoop()
        stopObservingAudioDevices()
        resetAudioSubscriptionReconciliation()
        resetRemoteVolumeQueue()
        self.room = nil
        delegateProxy = nil
        audioRepublishCoordinator.reset()
        activePolicyCeilingBps = nil
        baseChannelAudioProcessingConfig = .preset(.voice)
        audioProcessingBackendStatus = nil
        configuredChannelMediaACL = .audioOnly
        sfuChannelMediaACL = nil
        isServerMuted = false
        isServerDeafened = false
        isPTTActive = false
        isScreenShareEnabled = false
        isCameraEnabled = false
        setRecordingState(false)
        #if os(macOS)
        if #available(macOS 13.0, *),
           let controller = screenShareCaptureControllerStorage as? ScreenShareCaptureController {
            screenShareCaptureControllerStorage = nil
            Task { @MainActor in
                await controller.stopCapture(in: nil)
            }
        }
        #endif
        screenShareCaptureBackend = nil
        remoteVideoTracks = []
        remoteStreamAudioVolumes.removeAll()
        remoteStreamAudioMutedIDs.removeAll()
        videoQoSSnapshotsByTrackID.removeAll()
        participants = []
        localAudioLevel = 0.0
        localInputMonitorLevel = 0.0
        localInputMonitorSmoother.reset()
        activeChannelID = ""
        activeRoomName = ""
        activeServerURL = ""
        participantVolumes.removeAll()
        locallyMutedParticipantIDs.removeAll()
        clearE2EEKeysSync()

        let reason = Self.classifyDisconnectReason(error)
        endReconnectBackgroundTask()
        lastDisconnectReason = reason
        mediaPlaneState = .disconnected
        if let error {
            let mapped = Self.mapClientError(error)
            connectionState = .failed(mapped.errorDescription ?? reason.userFacingMessage ?? error.localizedDescription)
        } else {
            connectionState = .disconnected
        }
        onMediaStateChange?()
        onDownlinkAudioMixEvent?(.roomDisconnected)
        onDisconnectedWithReason?(reason)
    }

    fileprivate func handleRoomIsReconnecting(sourceRoom: Room?) {
        // Generation isolation: ignore reconnect callbacks from superseded rooms.
        guard let room, let sourceRoom, sourceRoom === room else { return }
        guard mediaPlaneState != .sdkReconnecting else { return }
        microphoneUplink = MicrophoneUplinkPolicy()
        beginReconnectBackgroundTask()
        mediaPlaneState = .sdkReconnecting
        onSDKReconnecting?()
        onMediaStateChange?()
    }

    fileprivate func handleRoomDidReconnect(sourceRoom: Room?) {
        // Generation isolation: ignore reconnect callbacks from superseded rooms.
        guard let room, let sourceRoom, sourceRoom === room else { return }
        endReconnectBackgroundTask()
        mediaPlaneState = .connected
        onSDKReconnected?()
        reconcileAudioSubscriptions(in: room)
        rebuildParticipants()
    }

    /// Maps LiveKit SDK errors, control-plane errors, and audio errors into the unified,
    /// localized, secret-redacted `MumboClientError`.
    public static func mapClientError(_ error: Error) -> MumboClientError {
        if let lkError = error as? LiveKitError {
            let safeMessage = MumboClientError.redactSecrets(lkError.localizedDescription)
            switch lkError.type {
            case .duplicateIdentity:
                return .duplicateIdentity(message: safeMessage)
            case .participantRemoved, .roomDeleted:
                return .kicked(message: safeMessage)
            case .serverShutdown:
                return .serverUnavailable(statusCode: nil, message: safeMessage)
            case .serverPingTimedOut, .timedOut:
                return .timeout(message: safeMessage)
            case .network, .webRTC:
                let lower = safeMessage.lowercased()
                if lower.contains("relay") || lower.contains("turn") {
                    return .turnRelayUnavailable(safeMessage)
                }
                return .networkUnavailable(message: safeMessage)
            case .failedToParseUrl, .invalidParameter, .failedToConvertData:
                return .mediaConfigurationInvalid(safeMessage)
            case .insufficientPermissions, .validation:
                return .forbidden(code: "livekit_forbidden", message: safeMessage)
            default:
                return .liveKit(code: "livekit_\(lkError.type)", message: safeMessage)
            }
        }
        return MumboClientError.from(error)
    }

    static func classifyDisconnectReason(_ error: LiveKitError?) -> MumboDisconnectReason {
        guard let error else { return .userInitiated }
        switch error.type {
        case .cancelled:
            return .userInitiated
        case .duplicateIdentity:
            return .duplicateIdentityRejected
        case .participantRemoved, .roomDeleted:
            return .kicked
        case .serverShutdown:
            return .serverUnavailable
        case .serverPingTimedOut, .timedOut:
            return .transportTimeout
        case .network, .webRTC:
            return .networkLoss
        case .failedToParseUrl, .invalidParameter, .failedToConvertData:
            return .invalidConfiguration
        case .insufficientPermissions, .validation:
            return classifyDisconnectMessage(error.localizedDescription, fallback: .invalidConfiguration)
        default:
            return classifyDisconnectMessage(error.localizedDescription, fallback: .unexpectedClose(message: "LiveKit disconnect (\(error.type))"))
        }
    }

    static func classifyDisconnectError(_ error: Error) -> MumboDisconnectReason {
        if let lkError = error as? LiveKitError {
            return classifyDisconnectReason(lkError)
        }
        if let apiError = error as? MumboAPIError,
           case let .httpError(statusCode, code, message) = apiError {
            return MumboDisconnectReason.classifyControlPlaneError(
                statusCode: statusCode,
                code: code,
                message: message
            )
        }
        return classifyDisconnectMessage(
            error.localizedDescription,
            fallback: .unexpectedClose(message: "connection failed")
        )
    }

    private static func classifyDisconnectMessage(
        _ rawMessage: String,
        fallback: MumboDisconnectReason
    ) -> MumboDisconnectReason {
        let lower = rawMessage.lowercased()
        if lower.contains("duplicate") || lower.contains("identity_in_use") || lower.contains("identity in use") || lower.contains("409") {
            return .duplicateIdentityRejected
        }
        if lower.contains("expired") || lower.contains("revoked") || lower.contains("unauthorized") || lower.contains("invalid token") || lower.contains("401") {
            return .tokenExpiredOrRevoked
        }
        if lower.contains("full") || lower.contains("max participants") || lower.contains("max_users") {
            return .channelFull
        }
        if lower.contains("kicked") || lower.contains("removed") {
            return .kicked
        }
        if lower.contains("timeout") || lower.contains("timed out") {
            return .transportTimeout
        }
        if lower.contains("network") || lower.contains("offline") || lower.contains("connection reset") {
            return .networkLoss
        }
        return fallback
    }

    private func handleIncomingChannelSwitchRPC(
        payload: String,
        callerIdentity: String,
        rpcRequestID: String,
        sourceRoom: Room?,
        expectedGeneration: UInt64
    ) async -> String {
        guard expectedGeneration == connectionGeneration,
              let room,
              let sourceRoom,
              sourceRoom === room else {
            return encodeAck(ChannelSwitchAck.rejected(requestID: rpcRequestID, error: .sourceRoomMismatch))
        }

        let localIdentity = room.localParticipant.identity?.stringValue
        let remoteIDs = Set(
            room.remoteParticipants.values
                .compactMap { $0.identity?.stringValue }
                .filter { !isActiveMixerParticipant($0) }
        )

        do {
            let command = try switchValidator.validate(
                payload: payload,
                callerIdentity: callerIdentity,
                rpcRequestID: rpcRequestID,
                activeRoomName: activeRoomName,
                activeServerURL: activeServerURL,
                localIdentity: localIdentity,
                remoteParticipantIdentities: remoteIDs
            )
            let identity = localIdentity ?? lastIdentity
            let displayName = (room.localParticipant.name?.isEmpty == false)
                ? room.localParticipant.name!
                : (lastDisplayName.isEmpty ? identity : lastDisplayName)
            let joinToken = command.asJoinTokenResponse(identity: identity, displayName: displayName)

            onChannelSwitchRequested?(command)

            switchTask?.cancel()
            switchTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.connect(
                    using: joinToken,
                    preserveParticipantAudioSettings: true,
                    preserveAudioSession: true
                )
            }

            return encodeAck(ChannelSwitchAck.accepted(for: command))
        } catch let validationError as ChannelSwitchValidationError {
            return encodeAck(ChannelSwitchAck.rejected(requestID: rpcRequestID, error: validationError))
        } catch {
            return encodeAck(ChannelSwitchAck(accepted: false, requestID: rpcRequestID, errorCode: "invalid_payload", message: "Channel switch rejected"))
        }
    }

    private func encodeAck(_ ack: ChannelSwitchAck) -> String {
        guard let data = try? encoder.encode(ack),
              let string = String(data: data, encoding: .utf8) else {
            return #"{"accepted":false,"request_id":""}"#
        }
        return string
    }

    private nonisolated static func rejectedAckJSON(requestID: String, errorCode: String, message: String) -> String {
        let ack = ChannelSwitchAck(accepted: false, requestID: requestID, errorCode: errorCode, message: message)
        guard let data = try? JSONEncoder().encode(ack),
              let string = String(data: data, encoding: .utf8) else {
            return #"{"accepted":false,"request_id":""}"#
        }
        return string
    }

    // MARK: - Structured Text/Byte Streams, Data Tracks & RPC

    private func registerStructuredHandlers(on targetRoom: Room) async throws {
        for topic in MumboRealtimeTopics.defaultTextTopics {
            try await targetRoom.registerTextStreamHandler(for: topic) { [weak self, weak sourceRoom = targetRoom] reader, senderIdentity in
                guard let self, let sourceRoom else { return }
                await self.handleIncomingTextStream(
                    reader: reader,
                    topic: topic,
                    senderIdentity: senderIdentity,
                    sourceRoom: sourceRoom
                )
            }
        }
        for topic in MumboRealtimeTopics.defaultByteTopics {
            try await targetRoom.registerByteStreamHandler(for: topic) { [weak self, weak sourceRoom = targetRoom] reader, senderIdentity in
                guard let self, let sourceRoom else { return }
                await self.handleIncomingByteStream(
                    reader: reader,
                    topic: topic,
                    senderIdentity: senderIdentity,
                    sourceRoom: sourceRoom
                )
            }
        }
        try await targetRoom.registerRpcMethod(MumboRealtimeTopics.rpcE2EEPublicKey) { [weak self, weak sourceRoom = targetRoom] data in
            guard let self else { return "{\"accepted\":false}" }
            return await self.handleIncomingE2EEPublicKeyRPC(
                payload: data.payload,
                callerIdentity: data.callerIdentity.stringValue,
                sourceRoom: sourceRoom
            )
        }
        try await targetRoom.registerRpcMethod(MumboRealtimeTopics.rpcE2EEKeyExchange) { [weak self, weak sourceRoom = targetRoom] data in
            guard let self else { return "{\"accepted\":false}" }
            return await self.handleIncomingE2EEKeyExchangeRPC(
                payload: data.payload,
                callerIdentity: data.callerIdentity.stringValue,
                sourceRoom: sourceRoom
            )
        }
        for (method, handler) in pendingRPCHandlers {
            await targetRoom.unregisterRpcMethod(method)
            try await targetRoom.registerRpcMethod(method) { invocation in
                let req = MumboRPCInvocation(
                    requestID: invocation.requestId,
                    method: method,
                    callerIdentity: invocation.callerIdentity.stringValue,
                    payload: invocation.payload,
                    responseTimeout: invocation.responseTimeout
                )
                guard req.payload.utf8.count <= MumboStreamLimits.maxRPCPayloadBytes else {
                    throw MumboStreamError.payloadTooLarge(
                        limit: MumboStreamLimits.maxRPCPayloadBytes,
                        actual: req.payload.utf8.count
                    )
                }
                return try await handler(req)
            }
        }
    }

    private nonisolated static func unregisterRoomHandlersOnly(
        on targetRoom: Room,
        textTopics: [String],
        byteTopics: [String],
        rpcMethods: [String],
        switchMethod: String
    ) async {
        for topic in textTopics {
            await targetRoom.unregisterTextStreamHandler(for: topic)
        }
        for topic in byteTopics {
            await targetRoom.unregisterByteStreamHandler(for: topic)
        }
        await targetRoom.unregisterRpcMethod(MumboRealtimeTopics.rpcE2EEPublicKey)
        await targetRoom.unregisterRpcMethod(MumboRealtimeTopics.rpcE2EEKeyExchange)
        for method in rpcMethods {
            await targetRoom.unregisterRpcMethod(method)
        }
        await targetRoom.unregisterRpcMethod(switchMethod)
    }

    private func cleanupStructuredHandlers(on targetRoom: Room) async {
        cancelDataTrackSubscriptions()
        for track in localDataTracksByName.values {
            track.unpublish()
        }
        localDataTracksByName.removeAll()
        for topic in MumboRealtimeTopics.defaultTextTopics {
            await targetRoom.unregisterTextStreamHandler(for: topic)
        }
        for topic in MumboRealtimeTopics.defaultByteTopics {
            await targetRoom.unregisterByteStreamHandler(for: topic)
        }
        await targetRoom.unregisterRpcMethod(MumboRealtimeTopics.rpcE2EEPublicKey)
        await targetRoom.unregisterRpcMethod(MumboRealtimeTopics.rpcE2EEKeyExchange)
        for method in pendingRPCHandlers.keys {
            await targetRoom.unregisterRpcMethod(method)
        }
    }

    private func cancelDataTrackSubscriptions() {
        for task in remoteDataTrackTasksBySID.values {
            task.cancel()
        }
        remoteDataTrackTasksBySID.removeAll()
    }

    nonisolated private func handleIncomingTextStream(
        reader: TextStreamReader,
        topic: String,
        senderIdentity: Participant.Identity,
        sourceRoom: Room
    ) async {
        guard await streamConcurrencyGate.tryAcquire() else { return }
        defer {
            Task { await self.streamConcurrencyGate.release() }
        }
        let info = reader.info
        guard var accumulator = try? MumboBoundedTextAccumulator(
            maxBytes: MumboStreamLimits.maxTextBytes,
            declaredTotalBytes: info.totalLength
        ) else {
            return
        }
        do {
            for try await chunk in reader {
                try accumulator.append(chunk)
            }
            let fullText = try accumulator.finalize()
            await deliverTextStream(
                text: fullText,
                topic: topic,
                senderIdentity: senderIdentity.stringValue,
                sourceRoom: sourceRoom
            )
        } catch {
            // Drop malformed, oversized, or cancelled incoming streams.
            return
        }
    }

    private func deliverTextStream(
        text: String,
        topic: String,
        senderIdentity: String,
        sourceRoom: Room
    ) {
        guard let room, sourceRoom === room else { return }
        let remoteParticipant = room.remoteParticipants.values.first {
            $0.identity?.stringValue == senderIdentity
        }
        let result = MumboTextMessage.decodeRemote(
            text: text,
            topic: topic,
            senderIdentity: senderIdentity,
            senderName: remoteParticipant?.name,
            activeChannelID: activeChannelID,
            localIdentity: room.localParticipant.identity?.stringValue,
            decoder: decoder
        )
        guard case let .success(message) = result else { return }
        onTextStreamReceived?(message)
        if message.topic == MumboRealtimeTopics.textChat {
            onChatMessageReceived?(message.asChatMessage())
        }
    }

    nonisolated private func handleIncomingByteStream(
        reader: ByteStreamReader,
        topic: String,
        senderIdentity: Participant.Identity,
        sourceRoom: Room
    ) async {
        guard await streamConcurrencyGate.tryAcquire() else { return }
        defer {
            Task { await self.streamConcurrencyGate.release() }
        }
        let info = reader.info
        guard var accumulator = try? MumboBoundedByteAccumulator(
            maxBytes: MumboStreamLimits.maxByteStreamBytes,
            declaredTotalBytes: info.totalLength
        ) else {
            return
        }
        do {
            for try await chunk in reader {
                try accumulator.append(chunk)
            }
            let data = try accumulator.finalize()
            let finalInfo = reader.info
            await deliverByteStream(
                id: finalInfo.id,
                topic: topic,
                senderIdentity: senderIdentity.stringValue,
                name: finalInfo.name,
                mimeType: finalInfo.mimeType,
                data: data,
                attributes: finalInfo.attributes,
                sourceRoom: sourceRoom
            )
        } catch {
            // Drop malformed, oversized, or cancelled incoming streams.
            return
        }
    }

    private func deliverByteStream(
        id: String,
        topic: String,
        senderIdentity: String,
        name: String?,
        mimeType: String,
        data: Data,
        attributes: [String: String],
        sourceRoom: Room
    ) {
        guard let room, sourceRoom === room else { return }
        let remoteParticipant = room.remoteParticipants.values.first {
            $0.identity?.stringValue == senderIdentity
        }
        let result = MumboByteStreamMessage.buildVerified(
            id: id,
            topic: topic,
            senderIdentity: senderIdentity,
            senderName: remoteParticipant?.name,
            activeChannelID: activeChannelID,
            localIdentity: room.localParticipant.identity?.stringValue,
            name: name,
            mimeType: mimeType,
            data: data,
            attributes: attributes
        )
        guard case let .success(message) = result else { return }
        onByteStreamReceived?(message)
    }

    fileprivate func handleRoomDidPublishDataTrack(
        participant: RemoteParticipant,
        track: RemoteDataTrack,
        sourceRoom: Room?
    ) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let trackName = track.info.name
        guard MumboRealtimeTopics.isValidTelemetryTopic(trackName) else { return }
        let sid = track.info.sid.stringValue
        let publisherID = participant.identity?.stringValue ?? track.publisherIdentity.stringValue
        remoteDataTrackTasksBySID[sid]?.cancel()
        remoteDataTrackTasksBySID[sid] = Task { [weak self, weak sourceRoom] in
            guard let stream = try? await track.subscribe(bufferSize: 16) else { return }
            for await frame in stream {
                guard !Task.isCancelled, let self, let sourceRoom else { break }
                await MainActor.run {
                    guard let activeRoom = self.room, activeRoom === sourceRoom else { return }
                    let result = MumboTelemetryFrame.decodeRemote(
                        payload: frame.payload,
                        trackName: trackName,
                        publisherIdentity: publisherID,
                        activeChannelID: self.activeChannelID,
                        localIdentity: activeRoom.localParticipant.identity?.stringValue,
                        timestampMs: frame.userTimestamp
                    )
                    if case let .success(decoded) = result {
                        self.onTelemetryFrameReceived?(decoded)
                    }
                }
            }
        }
    }

    fileprivate func handleRoomDidUnpublishDataTrack(sid: DataTrack.Sid, sourceRoom: Room?) {
        guard let room, let sourceRoom, sourceRoom === room else { return }
        let key = sid.stringValue
        remoteDataTrackTasksBySID[key]?.cancel()
        remoteDataTrackTasksBySID.removeValue(forKey: key)
    }

    private func rebuildParticipants() {
        guard let room else {
            let mediaChanged = !remoteVideoTracks.isEmpty || isScreenShareEnabled || isCameraEnabled || screenShareCaptureBackend != nil
            remoteVideoTracks = []
            isScreenShareEnabled = false
            isCameraEnabled = false
            screenShareCaptureBackend = nil
            participants = []
            if mediaChanged {
                onMediaStateChange?()
            }
            onStateChange?()
            return
        }

        let previousRemoteTracks = remoteVideoTracks
        let previousScreenShare = isScreenShareEnabled
        let previousCamera = isCameraEnabled

        let localScreenActive = activeVoiceStreamSplit
            ? splitStreamManager.isScreenShareEnabled
            : room.localParticipant.isScreenShareEnabled()
        let localCameraActive = room.localParticipant.isCameraEnabled()
        isScreenShareEnabled = localScreenActive
        isCameraEnabled = localCameraActive
        if !localScreenActive {
            screenShareCaptureBackend = nil
        }

        splitStreamManager.setParentDeafened(isDeafened)
        var nextRemoteTracks: [RemoteVideoTrackInfo] = []
        if activeVoiceStreamSplit {
            nextRemoteTracks = splitStreamManager.isConnected ? splitStreamManager.remoteVideoTracks : []
        } else {
            for remote in room.remoteParticipants.values {
                guard let remoteID = remote.identity?.stringValue,
                      !remoteID.isEmpty,
                      !isActiveMixerParticipant(remoteID) else { continue }
                let isWhip = Self.isWhipParticipant(remote, mixerIdentity: downlinkAudioRouting.mixerIdentity)
                let associatedAudioPub = remote.trackPublications.values.first { pub in
                    pub.kind == .audio && (pub.source == .screenShareAudio || isWhip)
                }
                for publication in remote.trackPublications.values where publication.kind == .video {
                    let source: MediaPublishSource = (publication.source == .screenShareVideo || isWhip) ? .screenShare : .camera
                    let kind: LiveStreamKind = isWhip ? .whipIngress : (source == .screenShare ? .screenShare : .camera)
                    let videoQoS = videoQoSSnapshotsByTrackID[publication.sid.stringValue]
                    nextRemoteTracks.append(
                        RemoteVideoTrackInfo(
                            id: publication.sid.stringValue,
                            participantID: remoteID,
                            source: source,
                            isSubscribed: publication.isSubscribed,
                            isMuted: publication.isMuted,
                            trackName: publication.name,
                            streamKind: kind,
                            width: videoQoS?.width ?? publication.dimensions.map { Int($0.width) },
                            height: videoQoS?.height ?? publication.dimensions.map { Int($0.height) },
                            fps: videoQoS?.fps,
                            hasAudioTrack: associatedAudioPub != nil,
                            audioTrackID: associatedAudioPub?.sid.stringValue,
                            codec: videoQoS?.codec
                        )
                    )
                }
            }
            nextRemoteTracks.sort { $0.id < $1.id }
        }
        remoteVideoTracks = nextRemoteTracks

        let mediaChanged = (nextRemoteTracks != previousRemoteTracks)
            || (localScreenActive != previousScreenShare)
            || (localCameraActive != previousCamera)

        var mapped: [MumboParticipant] = []

        if let localID = room.localParticipant.identity?.stringValue, !localID.isEmpty {
            let localName = (room.localParticipant.name?.isEmpty == false)
                ? room.localParticipant.name!
                : localID
            let localHardMuted = isLocalInputSuppressed
            let bridge = LiveKitAudioRackBridge.shared
            let inputSnap = bridge.inputLevelSnapshot()
            let useProcessorInput = !bridge.isSafeModeEnabled && inputSnap.hasProcessedFrames
            let fallbackLocal = MumboAudioDSPHelpers.amplitudeToNormalizedDBFS(room.localParticipant.audioLevel)
            let rawLocal: Float
            if localHardMuted {
                localLevelSmoother.reset()
                rawLocal = 0.0
            } else if useProcessorInput {
                rawLocal = localLevelSmoother.level > 0.0
                    ? localLevelSmoother.level
                    : MumboAudioDSPHelpers.displayMeterLevel(rms: inputSnap.rms, peak: inputSnap.peak)
            } else {
                rawLocal = localLevelSmoother.level > 0.0 ? localLevelSmoother.level : fallbackLocal
            }
            let localTalkingState = resolveLocalTalkingState(
                in: room,
                inputSnap: inputSnap,
                isProcessorActive: useProcessorInput
            )
            let localAttrs = room.localParticipant.attributes
            let localPriority = prioritySpeakerOverrides.contains(localID)
                || MumboPrioritySpeakerAttribute.parse(localAttrs[MumboPrioritySpeakerAttribute.attributeKey])
            mapped.append(
                MumboParticipant(
                    id: localID,
                    displayName: localName,
                    channelID: activeChannelID,
                    isMuted: localHardMuted || !room.localParticipant.isMicrophoneEnabled(),
                    isDeafened: isDeafened || isServerDeafened,
                    isServerMuted: isServerMuted || isServerDeafened,
                    isServerDeafened: isServerDeafened,
                    talkingState: localTalkingState,
                    isSelf: true,
                    isLocalMuted: false,
                    localVolume: 1.0,
                    audioLevel: rawLocal,
                    attributes: localAttrs.isEmpty ? nil : localAttrs,
                    isPrioritySpeaker: localPriority
                )
            )
        }

        for remote in room.remoteParticipants.values {
            guard let remoteID = remote.identity?.stringValue,
                  !remoteID.isEmpty,
                  !isActiveMixerParticipant(remoteID) else { continue }
            let remoteName = (remote.name?.isEmpty == false) ? remote.name! : remoteID
            let remoteServerDeafened = !remote.permissions.canSubscribe
            let remoteServerMuted = !remote.permissions.canPublish || remoteServerDeafened
            let remoteMuted = !remote.isMicrophoneEnabled() || remoteServerMuted
            let remoteHardMuted = remoteMuted || remoteServerDeafened
            let hasSubRawAudio = remote.trackPublications.values.contains(where: {
                $0.kind == .audio && $0.isSubscribed && !Self.isStreamAudioPublication($0, on: remote, mixerIdentity: downlinkAudioRouting.mixerIdentity)
            })
            let useLocalFusion = LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                for: remoteID,
                hasSubscribedAudioTrack: hasSubRawAudio,
                routing: downlinkAudioRouting
            )
            let remoteSmoother = remoteLevelSmoothers[remoteID]
            let rawRemote: Float
            let remoteTalking: Bool
            if remoteHardMuted {
                rawRemote = 0.0
                remoteTalking = false
            } else if !useLocalFusion {
                // Mixed-mode unsubscribed speaker: keep speaking avatar driven strictly by SFU active-speaker state.
                remoteTalking = remote.isSpeaking
                rawRemote = remoteTalking ? 0.65 : 0.0
            } else {
                let isMixActive = !LiveKitAudioRackBridge.shared.isSafeModeEnabled
                    && LiveKitAudioRackBridge.shared.outputLevelSnapshot().hasProcessedFrames
                    && !isDeafened
                    && !isServerDeafened
                let remoteMixQuiet = isMixActive
                    && remoteMixSilenceSeconds >= MumboAudioLevelBallistics.remote.talkingHoldSeconds
                if let remoteSmoother {
                    rawRemote = remoteSmoother.level
                    remoteTalking = remoteSmoother.isTalking || (remote.isSpeaking && !remoteMixQuiet)
                } else {
                    rawRemote = max(0.0, min(1.0, remote.audioLevel))
                    remoteTalking = (remote.isSpeaking && !remoteMixQuiet)
                        || rawRemote >= MumboAudioLevelBallistics.remote.talkingOnThreshold
                }
            }
            let remoteAttrs = remote.attributes
            let remotePriority = prioritySpeakerOverrides.contains(remoteID)
                || MumboPrioritySpeakerAttribute.parse(remoteAttrs[MumboPrioritySpeakerAttribute.attributeKey])
            mapped.append(
                MumboParticipant(
                    id: remoteID,
                    displayName: remoteName,
                    channelID: activeChannelID,
                    isMuted: remoteMuted,
                    isDeafened: remoteServerDeafened,
                    isServerMuted: remoteServerMuted,
                    isServerDeafened: remoteServerDeafened,
                    talkingState: remoteHardMuted ? .passive : (remoteTalking ? .talking : .passive),
                    isSelf: false,
                    isLocalMuted: locallyMutedParticipantIDs.contains(remoteID),
                    localVolume: participantVolumes[remoteID] ?? 1.0,
                    audioLevel: rawRemote,
                    attributes: remoteAttrs.isEmpty ? nil : remoteAttrs,
                    isPrioritySpeaker: remotePriority
                )
            )
        }

        mapped.sort { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        participants = mapped
        if mediaChanged {
            onMediaStateChange?()
        }
        onStateChange?()
    }

    private func isPrioritySpeaker(_ participant: Participant) -> Bool {
        let id = participant.identity?.stringValue ?? ""
        if prioritySpeakerOverrides.contains(id) {
            return true
        }
        return MumboPrioritySpeakerAttribute.parse(participant.attributes[MumboPrioritySpeakerAttribute.attributeKey])
    }

    private func makeDuckingParticipants(in room: Room) -> [PrioritySpeakerDuckingParticipant] {
        room.remoteParticipants.values.compactMap { remote in
            guard let remoteID = remote.identity?.stringValue,
                  !remoteID.isEmpty,
                  !isActiveMixerParticipant(remoteID) else { return nil }
            let rawRemote = max(0.0, min(1.0, remote.audioLevel))
            return PrioritySpeakerDuckingParticipant(
                id: remoteID,
                isPrioritySpeaker: isPrioritySpeaker(remote),
                isSpeaking: remote.isSpeaking || rawRemote > 0.05,
                isLocallyMuted: locallyMutedParticipantIDs.contains(remoteID),
                isRemoteMuted: !remote.isMicrophoneEnabled(),
                isSelf: false,
                localVolume: participantVolumes[remoteID] ?? ParticipantAudioPreference.defaultVolume
            )
        }
    }

    private func effectiveVolume(for participantID: String, in room: Room) -> Double {
        guard let remote = room.remoteParticipants.values.first(where: {
            $0.identity?.stringValue == participantID
        }) else {
            if isDeafened || locallyMutedParticipantIDs.contains(participantID) {
                return 0.0
            }
            return ParticipantAudioPreference.clampVolume(participantVolumes[participantID] ?? ParticipantAudioPreference.defaultVolume)
        }
        let rawRemote = max(0.0, min(1.0, remote.audioLevel))
        let state = PrioritySpeakerDuckingParticipant(
            id: participantID,
            isPrioritySpeaker: isPrioritySpeaker(remote),
            isSpeaking: remote.isSpeaking || rawRemote > 0.05,
            isLocallyMuted: locallyMutedParticipantIDs.contains(participantID),
            isRemoteMuted: !remote.isMicrophoneEnabled(),
            isSelf: false,
            localVolume: participantVolumes[participantID] ?? ParticipantAudioPreference.defaultVolume
        )
        return duckingController.effectiveVolume(for: state, isLocalDeafened: isDeafened)
    }

    private func updateDuckingAndPlayoutVolumes(in room: Room) {
        let now = ProcessInfo.processInfo.systemUptime
        let snapshots = makeDuckingParticipants(in: room)
        duckingController.step(participants: snapshots, isLocalDeafened: isDeafened, now: now)
        applyAllRemoteAudioPlayoutVolumes(in: room, snapshots: snapshots)

        if duckingController.isSettled {
            duckingEnvelopeTask?.cancel()
            duckingEnvelopeTask = nil
        } else if duckingEnvelopeTask == nil {
            duckingEnvelopeTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.duckingTickInterval)
                    guard !Task.isCancelled, let self, let activeRoom = self.room else { break }
                    let currentNow = ProcessInfo.processInfo.systemUptime
                    let currentSnapshots = self.makeDuckingParticipants(in: activeRoom)
                    self.duckingController.step(
                        participants: currentSnapshots,
                        isLocalDeafened: self.isDeafened,
                        now: currentNow
                    )
                    self.applyAllRemoteAudioPlayoutVolumes(in: activeRoom, snapshots: currentSnapshots)
                    if self.duckingController.isSettled {
                        self.duckingEnvelopeTask = nil
                        break
                    }
                }
            }
        }
    }

    private func applyAllRemoteAudioPlayoutVolumes(
        in room: Room,
        snapshots: [PrioritySpeakerDuckingParticipant]? = nil
    ) {
        let routing = downlinkAudioRouting
        let resolvedSnapshots = snapshots ?? makeDuckingParticipants(in: room)
        let volumesByID = duckingController.effectiveVolumes(for: resolvedSnapshots, isLocalDeafened: isDeafened)
        let globalGain = isDeafened ? 0.0 : MumboPreferencesStore.clampGlobalOutputVolume(globalOutputVolume)
        let updates: [(RemoteAudioTrack, Double)] = room.remoteParticipants.values.flatMap { participant in
            let remoteID = participant.identity?.stringValue ?? ""
            let baseVolume = volumesByID[remoteID] ?? effectiveVolume(for: remoteID, in: room)
            let localVolume = ParticipantAudioPreference.clampVolume(baseVolume * globalGain)
            return participant.trackPublications.values.compactMap { publication -> (RemoteAudioTrack, Double)? in
                guard publication.kind == .audio,
                      let track = publication.track as? RemoteAudioTrack else { return nil }
                let isStream = Self.isStreamAudioPublication(publication, on: participant, mixerIdentity: routing.mixerIdentity)
                switch LiveKitAudioMixPolicy.volumeRoute(for: remoteID, isStreamAudio: isStream, routing: routing) {
                case .streamAudio:
                    return (track, effectiveStreamAudioVolume(for: publication, on: participant))
                case let .serverMixTrack(mutedForTransition):
                    let mixGain = LiveKitAudioMixPolicy.resolvedMixTrackVolume(
                        isDeafened: isDeafened,
                        mutedForTransition: mutedForTransition || audioSubscriptionReconcileState.holdMixTrackMuted,
                        globalOutputVolume: globalOutputVolume
                    )
                    return (track, mixGain)
                case let .localTrack(mutedForFold):
                    return (track, mutedForFold ? 0.0 : localVolume)
                case .serverManagedDoNotTouch:
                    return nil
                }
            }
        }
        enqueueRemoteVolumeUpdates(updates)
    }

    private func enqueueRemoteVolumeUpdates(_ updates: [(RemoteAudioTrack, Double)]) {
        guard !updates.isEmpty else { return }
        var stamped: [(trackID: ObjectIdentifier, generation: UInt64, track: RemoteAudioTrack, volume: Double)] = []
        stamped.reserveCapacity(updates.count)
        for (track, volume) in updates {
            let trackID = ObjectIdentifier(track)
            volumeGeneration &+= 1
            let generation = volumeGeneration
            latestVolumeGenerationByTrack[trackID] = generation
            stamped.append((trackID, generation, track, volume))
        }

        let previousTask = volumeUpdateTask
        volumeUpdateTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard !Task.isCancelled, let self else { return }
            let tracksAndVolumes = stamped.compactMap { item -> (RemoteAudioTrack, Double)? in
                guard self.latestVolumeGenerationByTrack[item.trackID] == item.generation else {
                    return nil
                }
                return (item.track, item.volume)
            }
            guard !tracksAndVolumes.isEmpty else { return }
            await Task.detached(priority: .userInitiated) {
                for (track, volume) in tracksAndVolumes {
                    track.volume = volume
                }
            }.value
        }
    }

    private func resetRemoteVolumeQueue() {
        duckingEnvelopeTask?.cancel()
        duckingEnvelopeTask = nil
        duckingController.reset()
        volumeUpdateTask?.cancel()
        volumeUpdateTask = nil
        volumeGeneration &+= 1
        latestVolumeGenerationByTrack.removeAll()
    }
}

private final class LoopbackRenderAtomics: @unchecked Sendable {
    private let gainBits: UnsafeMutablePointer<Int32>
    private let mutedFlag: UnsafeMutablePointer<Int32>

    init(defaultGain: Float) {
        gainBits = .allocate(capacity: 1)
        gainBits.initialize(to: Int32(bitPattern: defaultGain.bitPattern))
        mutedFlag = .allocate(capacity: 1)
        mutedFlag.initialize(to: 0)
    }

    deinit {
        gainBits.deinitialize(count: 1)
        gainBits.deallocate()
        mutedFlag.deinitialize(count: 1)
        mutedFlag.deallocate()
    }

    func setGain(_ gain: Float) {
        MumboLockFreeAtomics.storeFloat(gain, to: gainBits)
    }

    func gain() -> Float {
        MumboLockFreeAtomics.loadFloat(gainBits)
    }

    func setMuted(_ muted: Bool) {
        MumboLockFreeAtomics.storeBool(muted, to: mutedFlag)
    }

    func isMuted() -> Bool {
        MumboLockFreeAtomics.loadBool(mutedFlag)
    }
}

private final class LoopbackRenderScratch: @unchecked Sendable {
    let maxChannels: Int
    let channelPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let sentinel: UnsafeMutablePointer<Float>

    init(maxChannels: Int) {
        let clamped = max(1, maxChannels)
        self.maxChannels = clamped
        sentinel = .allocate(capacity: 1)
        sentinel.initialize(to: 0.0)
        channelPtrs = .allocate(capacity: clamped)
        for ch in 0..<clamped {
            channelPtrs.advanced(by: ch).initialize(to: sentinel)
        }
    }

    deinit {
        channelPtrs.deinitialize(count: maxChannels)
        channelPtrs.deallocate()
        sentinel.deinitialize(count: 1)
        sentinel.deallocate()
    }
}

#if os(macOS) || os(iOS)
private final class LoopbackEngineHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var hasInputTap: Bool = false

    func install(engine: AVAudioEngine, sourceNode: AVAudioSourceNode, hasInputTap: Bool) {
        stopAndDetach()
        lock.lock()
        self.engine = engine
        self.sourceNode = sourceNode
        self.hasInputTap = hasInputTap
        lock.unlock()
    }

    func stopAndDetach() {
        lock.lock()
        let currentEngine = engine
        let currentSource = sourceNode
        let installedTap = hasInputTap
        engine = nil
        sourceNode = nil
        hasInputTap = false
        lock.unlock()

        guard let currentEngine else { return }
        if installedTap {
            currentEngine.inputNode.removeTap(onBus: 0)
        }
        currentEngine.stop()
        if let currentSource {
            currentEngine.detach(currentSource)
        }
    }

    deinit {
        stopAndDetach()
    }
}
#endif

private final class LoopbackRoomDelegateProxy: NSObject, RoomDelegate, @unchecked Sendable {
    weak var owner: LiveKitVoiceTransport?
    let isSubscriber: Bool

    init(owner: LiveKitVoiceTransport, isSubscriber: Bool) {
        self.owner = owner
        self.isSubscriber = isSubscriber
    }

    func room(
        _ room: Room,
        participant: RemoteParticipant,
        didSubscribeTrack publication: RemoteTrackPublication
    ) {
        guard isSubscriber else { return }
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleLoopbackSubscriberTrackSubscribed(sourceRoom: sourceRoom)
        }
    }
}

private final class RoomDelegateProxy: NSObject, RoomDelegate, @unchecked Sendable {
    weak var owner: LiveKitVoiceTransport?

    init(owner: LiveKitVoiceTransport) {
        self.owner = owner
    }

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        let identity = participant.identity?.stringValue ?? ""
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRemoteParticipantConnected(
                participantIdentity: identity,
                sourceRoom: sourceRoom
            )
        }
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        let identity = participant.identity?.stringValue ?? ""
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRemoteParticipantDisconnected(
                participantIdentity: identity,
                sourceRoom: sourceRoom
            )
        }
    }

    func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        notifyParticipantsChanged(from: room)
    }

    func room(_ room: Room, participant: Participant, didUpdateName name: String) {
        notifyParticipantsChanged(from: room)
    }

    func room(_ room: Room, participant: Participant, didUpdateAttributes attributes: [String: String]) {
        notifyParticipantsChanged(from: room)
    }

    func room(_ room: Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        // Track statistics are off by default in LiveKit Swift. Enable them
        // only on the microphone, without polling every room subscription.
        if publication.source == .microphone, let track = publication.track as? LocalAudioTrack {
            Task { await track.set(reportStatistics: true) }
        }
        notifyParticipantsChanged(from: room)
    }

    func room(_ room: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        notifyParticipantsChanged(from: room)
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidPublishRemoteTrack(sourceRoom: sourceRoom, participant: participant, publication: publication)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUnpublishRemoteTrack(
                sourceRoom: sourceRoom,
                participant: participant,
                publication: publication
            )
        }
    }

    func room(
        _ room: Room,
        participant: RemoteParticipant,
        didSubscribeTrack publication: RemoteTrackPublication
    ) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidSubscribeRemoteTrack(sourceRoom: sourceRoom, participant: participant, publication: publication)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUnsubscribeRemoteTrack(
                sourceRoom: sourceRoom,
                participant: participant,
                publication: publication
            )
        }
    }

    func room(
        _ room: Room,
        participant: Participant,
        trackPublication: TrackPublication,
        didUpdateIsMuted isMuted: Bool
    ) {
        notifyParticipantsChanged(from: room)
    }

    func room(
        _ room: Room,
        participant: RemoteParticipant?,
        didReceiveData data: Data,
        forTopic topic: String,
        encryptionType: EncryptionType
    ) {
        let senderIdentity = participant?.identity?.stringValue
        let senderName = participant?.name
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidReceiveData(
                data,
                topic: topic,
                sourceRoom: sourceRoom,
                senderIdentity: senderIdentity,
                senderName: senderName
            )
        }
    }

    func room(
        _ room: Room,
        participant: Participant,
        didUpdateConnectionQuality quality: ConnectionQuality
    ) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUpdateConnectionQuality(
                sourceRoom: sourceRoom,
                participant: participant,
                quality: quality
            )
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishDataTrack track: RemoteDataTrack) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidPublishDataTrack(
                participant: participant,
                track: track,
                sourceRoom: sourceRoom
            )
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnpublishDataTrack sid: DataTrack.Sid) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUnpublishDataTrack(sid: sid, sourceRoom: sourceRoom)
        }
    }

    func room(_ room: Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUpdateE2EEState(
                sourceRoom: sourceRoom,
                publication: trackPublication,
                state: state
            )
        }
    }

    func room(_ room: Room, didFailToDecryptDataWithEror error: LiveKitError) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidFailToDecryptData(sourceRoom: sourceRoom)
        }
    }

    func room(_ room: Room, participant: Participant, didUpdatePermissions permissions: ParticipantPermissions) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUpdatePermissions(
                sourceRoom: sourceRoom,
                participant: participant,
                permissions: permissions
            )
        }
    }
    func room(_ room: Room, didUpdateIsRecording isRecording: Bool) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUpdateIsRecording(sourceRoom: sourceRoom, isRecording: isRecording)
        }
    }

    func roomIsReconnecting(_ room: Room) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomIsReconnecting(sourceRoom: sourceRoom)
        }
    }

    func roomDidReconnect(_ room: Room) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidReconnect(sourceRoom: sourceRoom)
        }
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidDisconnect(sourceRoom: sourceRoom, error: error)
        }
    }

    private func notifyParticipantsChanged(from room: Room) {
        Task { @MainActor [weak self, weak sourceRoom = room] in
            self?.owner?.handleRoomDidUpdateParticipants(sourceRoom: sourceRoom)
        }
    }
}

#if os(macOS) || os(iOS)
/// Lock-free atomic snapshot published by `LocalMonitorAudioEngineDriver`'s input tap callback.
public struct MumboLocalMonitorLevelSnapshot: Equatable, Sendable {
    public let rms: Float
    public let peak: Float
    public let sampleRateHz: Int
    public let frameCount: Int
    public let hasFrames: Bool

    public static let empty = MumboLocalMonitorLevelSnapshot(
        rms: 0.0,
        peak: 0.0,
        sampleRateHz: 48_000,
        frameCount: 0,
        hasFrames: false
    )
}

/// Real-time-safe atomic level storage owned independently of `AVAudioEngine` so an in-flight
/// input tap callback can never race a deallocated driver (`#317` UAF prevention).
private final class LocalMonitorLevelSlots: @unchecked Sendable {
    private let rmsBits: UnsafeMutablePointer<Int32>
    private let peakBits: UnsafeMutablePointer<Int32>
    private let sampleRateAtomic: UnsafeMutablePointer<Int32>
    private let frameCountAtomic: UnsafeMutablePointer<Int32>
    private let hasFramesFlag: UnsafeMutablePointer<Int32>

    init() {
        rmsBits = .allocate(capacity: 1)
        rmsBits.initialize(to: 0)
        peakBits = .allocate(capacity: 1)
        peakBits.initialize(to: 0)
        sampleRateAtomic = .allocate(capacity: 1)
        sampleRateAtomic.initialize(to: 48_000)
        frameCountAtomic = .allocate(capacity: 1)
        frameCountAtomic.initialize(to: 0)
        hasFramesFlag = .allocate(capacity: 1)
        hasFramesFlag.initialize(to: 0)
    }

    deinit {
        rmsBits.deinitialize(count: 1)
        rmsBits.deallocate()
        peakBits.deinitialize(count: 1)
        peakBits.deallocate()
        sampleRateAtomic.deinitialize(count: 1)
        sampleRateAtomic.deallocate()
        frameCountAtomic.deinitialize(count: 1)
        frameCountAtomic.deallocate()
        hasFramesFlag.deinitialize(count: 1)
        hasFramesFlag.deallocate()
    }

    func store(rms: Float, peak: Float, sampleRateHz: Int, frameCount: Int) {
        let safeRMS = rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0
        let safePeak = peak.isFinite ? max(0.0, min(1.0, peak)) : 0.0
        let safeRate = Int32(max(8_000, min(Int(Int32.max), sampleRateHz)))
        let safeFrames = Int32(max(0, min(Int(Int32.max), frameCount)))
        MumboLockFreeAtomics.storeFloat(safeRMS, to: rmsBits)
        MumboLockFreeAtomics.storeFloat(safePeak, to: peakBits)
        MumboLockFreeAtomics.storeInt32(safeRate, to: sampleRateAtomic)
        MumboLockFreeAtomics.storeInt32(safeFrames, to: frameCountAtomic)
        MumboLockFreeAtomics.storeBool(true, to: hasFramesFlag)
    }

    func reset() {
        MumboLockFreeAtomics.storeFloat(0.0, to: rmsBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: peakBits)
        MumboLockFreeAtomics.storeInt32(0, to: frameCountAtomic)
        MumboLockFreeAtomics.storeBool(false, to: hasFramesFlag)
    }

    func snapshot() -> MumboLocalMonitorLevelSnapshot {
        MumboLocalMonitorLevelSnapshot(
            rms: MumboLockFreeAtomics.loadFloat(rmsBits),
            peak: MumboLockFreeAtomics.loadFloat(peakBits),
            sampleRateHz: Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic))),
            frameCount: Int(max(0, MumboLockFreeAtomics.loadInt32(frameCountAtomic))),
            hasFrames: MumboLockFreeAtomics.loadBool(hasFramesFlag)
        )
    }
}

/// Real `AVAudioEngine`-backed local-monitor microphone driver for both macOS and iOS.
///
/// Safety invariants:
/// - **Zero network uplink:** Never touches LiveKit `Room`, `LocalParticipant`, or `AudioManager`.
/// - **No feedback loop:** Never connects `inputNode` to `mainMixerNode` or `outputNode`.
/// - **UAF & double-producer prevention:** Always executes `removeTap(onBus: 0)` and `engine.stop()`
///   before replacing, reconfiguring, or releasing `AVAudioEngine`; the tap closure captures only
///   lock-free `LocalMonitorLevelSlots`, `MumboInStreamAudioGate`, and `MumboAtomicInputChannelMapping`.
public final class LocalMonitorAudioEngineDriver: MumboAudioSessionDriver, @unchecked Sendable {
    private static let tapBufferSize: AVAudioFrameCount = 1024

    private let controlLock = NSLock()
    private let inputGate: MumboInStreamAudioGate
    private let inputChannelMapping: MumboAtomicInputChannelMapping
    private let levelSlots = LocalMonitorLevelSlots()
    private var engine: AVAudioEngine?
    private var hasInputTap: Bool = false
    private var isRunning: Bool = false
    private var preferredInputDeviceUID: String?
    private var activeInputDeviceUID: String?
    #if os(iOS)
    /// Set once by the owning transport before the first call.
    var callAudioSession: MumboCallAudioSession?
    #endif

    public init(
        inputGate: MumboInStreamAudioGate = MumboInStreamAudioGate(),
        inputChannelMapping: MumboAtomicInputChannelMapping = MumboAtomicInputChannelMapping()
    ) {
        self.inputGate = inputGate
        self.inputChannelMapping = inputChannelMapping
    }

    deinit {
        stopLocalMonitor()
    }

    public func levelSnapshot() -> MumboLocalMonitorLevelSnapshot {
        levelSlots.snapshot()
    }

    public func setPreferredInputDeviceUID(_ uid: String?) {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        controlLock.lock()
        defer { controlLock.unlock() }

        let changed = (preferredInputDeviceUID != normalized)
        preferredInputDeviceUID = normalized
        guard changed && isRunning else { return }
        // Restart strictly while holding `controlLock` so a concurrent `stopLocalMonitor()`
        // or `enterActiveCallMode()` can never race and get re-started in `.idleAmbient`.
        try? startEngineLocked(targetUID: normalized)
    }

    public func startLocalMonitor() throws {
        controlLock.lock()
        defer { controlLock.unlock() }

        let targetUID = preferredInputDeviceUID
        if isRunning && activeInputDeviceUID == targetUID {
            return
        }

        try startEngineLocked(targetUID: targetUID)
    }

    private func startEngineLocked(targetUID: String?) throws {
        stopEngineLocked()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
        )
        try session.setActive(true)
        #endif

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode

        #if os(macOS)
        if let targetUID,
           let deviceID = Self.audioDeviceID(forUID: targetUID),
           let audioUnit = inputNode.audioUnit {
            var mutableDeviceID = deviceID
            _ = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableDeviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }
        #endif

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            throw MumboAudioSessionError.driverFailure("No audio input hardware available.")
        }

        let capturedSlots = levelSlots
        let capturedGate = inputGate
        let capturedMapping = inputChannelMapping
        // Capture only lock-free retained boxes; never capture `self` in the RT tap callback.
        inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: nil) { buffer, _ in
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            guard frameCount > 0, channelCount > 0 else { return }

            let mapping = capturedMapping.load()
            let gain = capturedGate.inputGain

            if let floatChannels = buffer.floatChannelData {
                let levels = Self.computeMappedLevels(
                    channels: floatChannels,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    mapping: mapping,
                    gain: gain
                )
                capturedSlots.store(
                    rms: levels.rms,
                    peak: levels.peak,
                    sampleRateHz: Int(buffer.format.sampleRate.rounded()),
                    frameCount: frameCount
                )
            } else {
                capturedSlots.store(
                    rms: 0.0,
                    peak: 0.0,
                    sampleRateHz: Int(buffer.format.sampleRate.rounded()),
                    frameCount: frameCount
                )
            }
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            newEngine.stop()
            levelSlots.reset()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            throw MumboAudioSessionError.driverFailure(error.localizedDescription)
        }

        engine = newEngine
        hasInputTap = true
        isRunning = true
        activeInputDeviceUID = targetUID
    }

    public func stopLocalMonitor() {
        controlLock.lock()
        let wasRunning = isRunning
        stopEngineLocked()
        controlLock.unlock()

        #if os(iOS)
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    public func enterActiveCallMode() throws {
        // Coordinator stops local monitor serially before entering active call; keep defensive teardown.
        controlLock.lock()
        stopEngineLocked()
        controlLock.unlock()
        #if os(iOS)
        callAudioSession?.callWillStart()
        #endif
    }

    public func leaveActiveCallMode() {
        // Hand control back to coordinator reconciliation.
        #if os(iOS)
        callAudioSession?.callDidEnd()
        #endif
    }

    public func deactivateToAmbient() {
        controlLock.lock()
        stopEngineLocked()
        controlLock.unlock()

        #if os(iOS)
        // CallKit deactivates the session when the system call ends.
        if callAudioSession?.isSystemOwned == true { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    public func currentPermissionStatus() -> MumboAudioPermissionStatus {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return .granted
        case .denied: return .denied
        case .undetermined: return .undetermined
        @unknown default: return .denied
        }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .undetermined
        @unknown default: return .denied
        }
        #endif
    }

    public func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        await AVAudioApplication.requestRecordPermission()
        #else
        await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    /// Computes gain-adjusted, soft-limited RMS/peak obeying `MumboInputChannelMapping` with zero allocations.
    public static func computeMappedLevels(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        mapping: MumboInputChannelMapping,
        gain: Float
    ) -> (rms: Float, peak: Float) {
        MumboAudioDSPHelpers.computeMappedLevels(
            channels: channels,
            channelCount: channelCount,
            frameCount: frameCount,
            mapping: mapping,
            gain: gain
        )
    }

    private func stopEngineLocked() {
        let currentEngine = engine
        let installedTap = hasInputTap
        engine = nil
        hasInputTap = false
        isRunning = false
        activeInputDeviceUID = nil

        if let currentEngine {
            if installedTap {
                currentEngine.inputNode.removeTap(onBus: 0)
            }
            currentEngine.stop()
        }
        levelSlots.reset()
    }

    #if os(macOS)
    private static func audioDeviceID(forUID deviceUID: String) -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return nil
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        for deviceID in deviceIDs {
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uidRef) == noErr,
                  let uid = uidRef?.takeRetainedValue() as String?,
                  uid == deviceUID else {
                continue
            }
            return deviceID
        }
        return nil
    }
    #endif
}
#endif
