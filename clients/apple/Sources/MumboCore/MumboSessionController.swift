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
    public private(set) var controlPlaneState: ControlPlaneState = .disconnected
    public private(set) var mediaPlaneState: MediaPlaneState = .disconnected
    public private(set) var generations = MumboConnectionGenerations()
    public private(set) var isNetworkAvailable: Bool = true
    public private(set) var lastNotice: String?
    public private(set) var lastClientError: MumboClientError?
    public private(set) var lastDesiredMuted: Bool = false
    public private(set) var lastDesiredDeafened: Bool = false
    public private(set) var restoreTarget: MumboSessionRestoreTarget?
    public var toastCooldown = MumboToastCooldown(cooldownSeconds: 4.0)
    public var onNotice: ((String, MumboToastType, Bool) -> Void)?
    public private(set) var transmitMode: String = "vad"
    public private(set) var isTransmitting: Bool = false
    public private(set) var loopbackStatus: MumboLoopbackStatus = .off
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
    public let diagnosticsLogBuffer: MumboDiagnosticsLogBuffer
    public var audioRackAdapter: (any MumboAudioRackMCPAdapter)?
    public let reconnectPolicy: MumboReconnectPolicy
    private var recoveryMachine: MumboConnectionRecoveryMachine
    private var networkPathGate = MumboNetworkPathRecoveryGate(minTriggerIntervalSeconds: 1.0)
    private let nowProvider: @Sendable () -> Date
    private let sleepProvider: (@Sendable (Duration) async throws -> Void)?
    private let jitterProvider: @Sendable () -> Double
    private let tokenRefreshProvider: (@Sendable (MumboAPIClient, String, JoinTokenRequest) async throws -> JoinTokenResponse)?
    private var cachedJoinToken: JoinTokenResponse?
    private var cachedDisplayName: String = ""
    private var reconnectTask: Task<Void, Never>?
    private var tokenRefreshTask: Task<Void, Never>?
    #if canImport(Network)
    private var networkPathObserver: MumboNetworkPathObserver?
    #endif
    private var nextChatID: UInt64 = 1

    private var nextEventID: UInt64 = 1
    private let isoFormatter: ISO8601DateFormatter
    private weak var boundStore: MumboSessionStore?
    private var storeBinding: AnyCancellable?
    private var loopbackBinding: AnyCancellable?

    public init(
        platform: String = "apple",
        apiClient: MumboAPIClient? = nil,
        transport: any VoiceTransport,
        channels: [MumboChannel] = [],
        diagnosticsLogBuffer: MumboDiagnosticsLogBuffer = MumboDiagnosticsLogBuffer(
            capacity: MumboDiagnosticsLogBuffer.defaultCapacity,
            policy: MumboLogPolicy(defaultLevel: .info)
        ),
        reconnectPolicy: MumboReconnectPolicy = .longDisconnect,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        sleepProvider: (@Sendable (Duration) async throws -> Void)? = nil,
        jitterProvider: @escaping @Sendable () -> Double = { Double.random(in: 0.0...1.0) },
        tokenRefreshProvider: (@Sendable (MumboAPIClient, String, JoinTokenRequest) async throws -> JoinTokenResponse)? = nil
    ) {
        self.platform = platform
        self.apiClient = apiClient
        self.transport = transport
        self.channels = channels
        self.diagnosticsLogBuffer = diagnosticsLogBuffer
        self.reconnectPolicy = reconnectPolicy
        self.recoveryMachine = MumboConnectionRecoveryMachine(policy: reconnectPolicy)
        self.nowProvider = nowProvider
        self.sleepProvider = sleepProvider
        self.jitterProvider = jitterProvider
        self.tokenRefreshProvider = tokenRefreshProvider
        self.isoFormatter = ISO8601DateFormatter()
        let existingSwitchHandler = transport.onChannelSwitchRequested
        transport.onChannelSwitchRequested = { [weak self] command in
            existingSwitchHandler?(command)
            self?.handleChannelSwitch(command)
        }
        let existingSDKReconnecting = transport.onSDKReconnecting
        transport.onSDKReconnecting = { [weak self] in
            existingSDKReconnecting?()
            self?.handleSDKReconnecting()
        }
        let existingSDKReconnected = transport.onSDKReconnected
        transport.onSDKReconnected = { [weak self] in
            existingSDKReconnected?()
            self?.handleSDKReconnected()
        }
        let existingDisconnectedWithReason = transport.onDisconnectedWithReason
        transport.onDisconnectedWithReason = { [weak self] reason in
            existingDisconnectedWithReason?(reason)
            self?.handleTransportDisconnected(reason: reason)
        }
        let existingAudioHealthWarning = transport.onAudioHealthWarning
        transport.onAudioHealthWarning = { [weak self] message in
            existingAudioHealthWarning?(message)
            self?.recordDiagnosticsLog(level: .warning, category: .audio, message: message)
        }
        let existingJoinTiming = transport.onJoinTimingSnapshot
        transport.onJoinTimingSnapshot = { [weak self] snapshot in
            existingJoinTiming?(snapshot)
            self?.recordDiagnosticsLog(
                level: .info,
                category: .audio,
                message: snapshot.redactedSummary()
            )
        }
        recordEvent(type: "session_initialized", summary: "MumboSessionController ready")
    }

    deinit {
        reconnectTask?.cancel()
        tokenRefreshTask?.cancel()
        #if canImport(Network)
        networkPathObserver?.stop()
        #endif
    }

    /// Starts observing live `NWPathMonitor` availability updates.
    /// Signal-only: never initiates connections or tears down active calls.
    public func startNetworkPathMonitoring() {
        #if canImport(Network)
        guard networkPathObserver == nil else { return }
        let observer = MumboNetworkPathObserver { [weak self] isAvailable in
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChanged(isAvailable: isAvailable)
            }
        }
        networkPathObserver = observer
        observer.start()
        #endif
    }

    /// Stops observing `NWPathMonitor` updates.
    public func stopNetworkPathMonitoring() {
        #if canImport(Network)
        networkPathObserver?.stop()
        networkPathObserver = nil
        #endif
    }

    public var isVoiceActive: Bool {
        mediaPlaneState.isVoiceActive
    }

    public var isFullyConnected: Bool {
        controlPlaneState == .connected && mediaPlaneState == .connected
    }

    public var connectionHealth: DualPlaneConnectionHealth {
        DualPlaneConnectionHealth(
            controlPlaneState: controlPlaneState,
            mediaPlaneState: mediaPlaneState
        )
    }

    /// Indicates whether a fresh pre-fetched join token is currently cached in memory (never exposes the raw JWT).
    public var hasCachedJoinToken: Bool {
        cachedJoinToken != nil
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

    public var currentAudioHealth: MumboAudioHealthSnapshot? {
        transport.currentAudioHealth
    }

    public func fetchMediaQoS() async -> MediaQoSSnapshot? {
        await transport.fetchMediaQoS()
    }

    @discardableResult
    public func recordDiagnosticsLog(
        level: MumboLogLevel,
        category: MumboLogCategory,
        message: String,
        metadata: [String: String] = [:]
    ) -> MumboLogEntry? {
        diagnosticsLogBuffer.log(
            level: level,
            category: category,
            message: MumboClientMCPServer.redactDiagnosticsTextForMCP(message),
            metadata: MumboClientMCPServer.redactDiagnosticsMetadataForMCP(metadata)
        )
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
        updateLoopbackStatus(store.loopbackStatus)
        loopbackBinding = Publishers.MergeMany([
            store.$loopbackMode.map { _ in () }.eraseToAnyPublisher(),
            store.$isLoopbackActive.map { _ in () }.eraseToAnyPublisher(),
            store.$loopbackGain.map { _ in () }.eraseToAnyPublisher(),
            store.$activeLoopbackSessionID.map { _ in () }.eraseToAnyPublisher(),
            store.audioTelemetry.$loopbackAudioLevel.map { _ in () }.eraseToAnyPublisher(),
            store.audioTelemetry.$loopbackTelemetry.map { _ in () }.eraseToAnyPublisher(),
            store.$loopbackError.map { _ in () }.eraseToAnyPublisher(),
            store.$isChannelUplinkPausedForLoopback.map { _ in () }.eraseToAnyPublisher(),
            store.$isDeafened.map { _ in () }.eraseToAnyPublisher(),
            store.$isServerDeafened.map { _ in () }.eraseToAnyPublisher()
        ])
        .sink { [weak self, weak store] in
            guard let self, let store else { return }
            self.updateLoopbackStatus(store.loopbackStatus)
        }
    }

    public func unbindStore() {
        storeBinding?.cancel()
        storeBinding = nil
        loopbackBinding?.cancel()
        loopbackBinding = nil
        boundStore = nil
    }

    /// Updates read-only loopback status exposed through MCP snapshots and emits a redacted
    /// debug event when mode, active flag, or session ID changes.
    public func updateLoopbackStatus(_ status: MumboLoopbackStatus) {
        let previous = loopbackStatus
        loopbackStatus = status
        if previous.mode != status.mode
            || previous.isActive != status.isActive
            || previous.activeSessionID != status.activeSessionID {
            recordEvent(
                type: "loopback_state_changed",
                summary: "\(status.mode.rawValue) (active=\(status.isActive))",
                data: [
                    "mode": .string(status.mode.rawValue),
                    "is_active": .bool(status.isActive),
                    "is_uplink_paused": .bool(status.isUplinkPaused),
                    "is_output_muted": .bool(status.isOutputMuted),
                    "active_session_id": status.activeSessionID.map(JSONValue.string) ?? .null
                ]
            )
        }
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
        let requestGen = generations.nextConnectionRequest()
        let join = try await apiClient.requestJoinToken(
            channelID: id,
            request: JoinTokenRequest(
                identity: identity,
                displayName: displayName,
                metadata: metadata
            )
        )
        guard generations.matchesConnectionRequest(requestGen) else {
            throw CancellationError()
        }
        if boundStore != nil, transport.connectionState != .disconnected {
            await transport.disconnect()
        }
        guard generations.matchesConnectionRequest(requestGen) else {
            throw CancellationError()
        }
        try await connect(using: join, requestGeneration: requestGen)
        return join
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        let requestGen = generations.nextConnectionRequest()
        try await connect(using: joinToken, requestGeneration: requestGen)
    }

    private func connect(
        using joinToken: JoinTokenResponse,
        requestGeneration: UInt64,
        isRecovery: Bool = false,
        expectedReconnectGeneration: UInt64? = nil
    ) async throws {
        let reconnectGen: UInt64
        if isRecovery {
            // Preserve the active reconnectGeneration and reconnectTask handle so external
            // cancellation can cancel in-flight connects and caller catch guards stay valid.
            tokenRefreshTask?.cancel()
            tokenRefreshTask = nil
            reconnectGen = expectedReconnectGeneration ?? generations.reconnectGeneration
            if Task.isCancelled {
                throw CancellationError()
            }
        } else {
            cancelRecoveryTasks()
            reconnectGen = generations.nextReconnect()
        }
        let mediaGen = generations.nextMediaAttempt()

        selectedChannelID = joinToken.channelID
        identity = joinToken.identity
        cachedDisplayName = joinToken.displayName
        let desiredMuted = isRecovery ? lastDesiredMuted : transport.isMuted
        let desiredDeafened = isRecovery ? lastDesiredDeafened : transport.isDeafened
        lastDesiredMuted = desiredMuted
        lastDesiredDeafened = desiredDeafened
        mediaPlaneState = .connecting

        if !isRecovery {
            _ = recoveryMachine.beginConnect()
        }
        let machineGen = recoveryMachine.currentGeneration

        do {
            try await transport.connect(using: joinToken)
            guard generations.matchesConnectionRequest(requestGeneration),
                  generations.matchesMediaAttempt(mediaGen),
                  generations.matchesReconnect(reconnectGen) else {
                return
            }

            if isRecovery {
                try? await restoreDesiredAudioFlags(wasMuted: desiredMuted, wasDeafened: desiredDeafened)
                guard generations.matchesConnectionRequest(requestGeneration),
                      generations.matchesMediaAttempt(mediaGen) else {
                    return
                }
            }

            _ = recoveryMachine.didConnect(
                roomName: joinToken.roomName,
                generation: machineGen,
                connectedAt: nowProvider()
            )
            lastClientError = nil
            cachedJoinToken = joinToken
            restoreTarget = MumboSessionRestoreTarget(
                canonicalServerURL: apiClient?.baseURL.absoluteString ?? joinToken.url,
                serverKey: boundStore?.currentServerKey,
                identity: joinToken.identity,
                channelID: joinToken.channelID,
                displayName: joinToken.displayName,
                wasMuted: desiredMuted,
                wasDeafened: desiredDeafened
            )
            mediaPlaneState = .connected
            boundStore?.applyJoinedChannel(channelID: joinToken.channelID)
            selectedChannelID = joinToken.channelID
            identity = joinToken.identity
            scheduleProactiveTokenRefresh(
                for: joinToken,
                requestGeneration: requestGeneration,
                reconnectGeneration: reconnectGen
            )
            // Never record the raw JWT token in debug events.
            recordEvent(
                type: isRecovery ? "reconnected" : "connected",
                summary: joinToken.roomName,
                data: [
                    "channel_id": .string(joinToken.channelID),
                    "room_name": .string(joinToken.roomName),
                    "identity": .string(joinToken.identity),
                    "was_muted": .bool(desiredMuted),
                    "was_deafened": .bool(desiredDeafened)
                ]
            )
        } catch {
            if generations.matchesConnectionRequest(requestGeneration),
               generations.matchesMediaAttempt(mediaGen) {
                mediaPlaneState = .disconnected
                lastClientError = MumboClientError.from(error)
            }
            throw error
        }
    }

    public func disconnect() async {
        _ = generations.nextConnectionRequest()
        _ = generations.nextMediaAttempt()
        _ = generations.nextControlStream()
        _ = generations.nextReconnect()
        let pendingReconnect = reconnectTask
        let pendingRefresh = tokenRefreshTask
        reconnectTask = nil
        tokenRefreshTask = nil
        pendingReconnect?.cancel()
        pendingRefresh?.cancel()
        _ = recoveryMachine.cancelByUser()
        cachedJoinToken = nil
        restoreTarget = nil
        mediaPlaneState = .disconnected
        await transport.disconnect()
        await pendingReconnect?.value
        await pendingRefresh?.value
        recordEvent(type: "disconnected", summary: "voice transport disconnected")
    }

    // MARK: - Dual-Plane Recovery & Generation Isolation

    /// Resumes recovery after platform secure storage unlocks from a transient
    /// `errSecInteractionNotAllowed` pause, preserving the original identity.
    public func handleCredentialStoreUnlocked() {
        guard case .pausedCredentialLocked = recoveryMachine.state else { return }
        let requestGen = generations.connectionRequestGeneration
        let reconnectGen = generations.nextReconnect()
        let effect = recoveryMachine.credentialStoreUnlocked(
            isNetworkAvailable: isNetworkAvailable,
            jitterUnit: jitterProvider()
        )
        recordEvent(
            type: "credential_store_unlocked",
            summary: "Resuming reconnect with preserved identity"
        )
        applyRecoveryEffect(
            effect,
            requestGeneration: requestGen,
            reconnectGeneration: reconnectGen
        )
    }

    /// Updates control-plane state without ever tearing down an active LiveKit voice session.
    /// When `generation` is provided, stale updates that do not match `controlStreamGeneration` are ignored.
    @discardableResult
    public func updateControlPlaneState(_ state: ControlPlaneState, generation: UInt64? = nil) -> Bool {
        if let generation {
            guard generations.matchesControlStream(generation) else { return false }
        }
        controlPlaneState = state
        if state != .connected && mediaPlaneState.isVoiceActive {
            recordEvent(
                type: "control_plane_degraded",
                summary: "Control plane \(state.label); voice media kept active",
                data: [
                    "control_plane_state": state.jsonValue(formatter: isoFormatter),
                    "media_plane_state": mediaPlaneState.jsonValue(formatter: isoFormatter),
                    "is_voice_active": .bool(isVoiceActive)
                ]
            )
            if case .reconnecting = state {
                emitNotice("Control plane reconnecting; voice stays active.", type: .info, cooldownKey: "control_reconnecting")
            }
        }
        return true
    }

    /// Advances `controlStreamGeneration` when starting a new control-plane stream and returns the new token.
    @discardableResult
    public func beginControlStreamGeneration() -> UInt64 {
        generations.nextControlStream()
    }

    /// Handles `NWPathMonitor` availability updates.
    /// Never disconnects active voice or control sessions on Wi-Fi <-> cellular transitions.
    /// When waiting in a backoff delay and connectivity returns, triggers a rate-limited immediate retry.
    public func handleNetworkPathChanged(isAvailable: Bool) {
        isNetworkAvailable = isAvailable
        recordEvent(
            type: "network_path_changed",
            summary: isAvailable ? "network satisfied" : "network unavailable",
            data: ["available": .bool(isAvailable)]
        )

        let isWaiting: Bool = {
            if case .reconnecting = mediaPlaneState { return true }
            if case .pausedOffline = recoveryMachine.state { return true }
            return false
        }()

        if !isAvailable {
            if case .reconnecting = recoveryMachine.state {
                _ = recoveryMachine.networkAvailabilityChanged(isAvailable: false, jitterUnit: jitterProvider())
                reconnectTask?.cancel()
                reconnectTask = nil
                mediaPlaneState = .reconnecting(attempt: currentReconnectAttempt(), nextRetryAt: nil)
            }
            return
        }

        if isWaiting,
           networkPathGate.shouldTriggerImmediateReconnect(
               isNetworkAvailable: true,
               isWaitingToReconnect: true,
               now: nowProvider()
           ) {
            if case .pausedOffline = recoveryMachine.state {
                _ = recoveryMachine.networkAvailabilityChanged(isAvailable: true, jitterUnit: jitterProvider())
            }
            if case .reconnecting = recoveryMachine.state {
                _ = recoveryMachine.retryTimerFired(generation: recoveryMachine.currentGeneration)
            }
            reconnectTask?.cancel()
            reconnectTask = nil
            let requestGen = generations.connectionRequestGeneration
            let reconnectGen = generations.nextReconnect()
            startImmediateRecoveryAttempt(requestGeneration: requestGen, reconnectGeneration: reconnectGen)
        }
    }

    /// Called when LiveKit SDK enters its built-in ICE/signaling reconnect loop.
    /// Never triggers concurrent app-layer `connect()` or `disconnect()`.
    public func handleSDKReconnecting(expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, !generations.matchesConnectionRequest(expectedGeneration) {
            return
        }
        guard mediaPlaneState == .connected || mediaPlaneState == .sdkReconnecting else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        _ = generations.nextReconnect()
        mediaPlaneState = .sdkReconnecting
        recordEvent(type: "media_sdk_reconnecting", summary: "LiveKit SDK reconnecting; app-layer reconnect suppressed")
        emitNotice("Reconnecting voice…", type: .info, cooldownKey: "media_sdk_reconnecting")
    }

    /// Called when LiveKit SDK completes its built-in reconnect loop cleanly.
    public func handleSDKReconnected(expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, !generations.matchesConnectionRequest(expectedGeneration) {
            return
        }
        guard mediaPlaneState == .sdkReconnecting || mediaPlaneState == .connected else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        mediaPlaneState = .connected
        _ = recoveryMachine.didConnect(
            roomName: restoreTarget?.channelID ?? (selectedChannelID ?? ""),
            generation: recoveryMachine.currentGeneration,
            connectedAt: nowProvider()
        )
        recordEvent(type: "media_sdk_reconnected", summary: "LiveKit SDK reconnected")
        emitNotice("Voice reconnected.", type: .success, cooldownKey: "media_reconnected")
    }

    /// Handles a classified disconnect from the transport after LiveKit SDK has given up.
    public func handleTransportDisconnected(
        reason: MumboDisconnectReason,
        expectedGeneration: UInt64? = nil
    ) {
        if let expectedGeneration, !generations.matchesConnectionRequest(expectedGeneration) {
            return
        }
        if mediaPlaneState == .disconnected && restoreTarget == nil {
            return
        }

        cancelRecoveryTasks()
        let requestGen = generations.connectionRequestGeneration
        let reconnectGen = generations.nextReconnect()

        if reason == .userInitiated {
            _ = recoveryMachine.cancelByUser()
            cachedJoinToken = nil
            restoreTarget = nil
            mediaPlaneState = .disconnected
            recordEvent(type: "media_disconnected", summary: "user initiated")
            return
        }

        if reason.isDeferredForCredentialUnlock {
            let effect = recoveryMachine.didDisconnect(
                reason: reason,
                generation: recoveryMachine.currentGeneration,
                isNetworkAvailable: isNetworkAvailable,
                jitterUnit: jitterProvider(),
                disconnectedAt: nowProvider()
            )
            applyRecoveryEffect(
                effect,
                requestGeneration: requestGen,
                reconnectGeneration: reconnectGen
            )
            return
        }

        if reason.isTerminalStop {
            _ = recoveryMachine.didDisconnect(
                reason: reason,
                generation: recoveryMachine.currentGeneration,
                isNetworkAvailable: isNetworkAvailable,
                jitterUnit: jitterProvider(),
                disconnectedAt: nowProvider()
            )
            cachedJoinToken = nil
            restoreTarget = nil
            mediaPlaneState = .disconnected
            let clientError = MumboClientError.fromDisconnectReason(reason)
            lastClientError = clientError
            let message = clientError.errorDescription ?? reason.userFacingMessage ?? "Voice connection ended."
            recordEvent(
                type: "media_terminal_disconnect",
                summary: message,
                data: ["reason": .string(String(describing: reason)), "error_code": .string(clientError.code)]
            )
            emitNotice(message, type: .error, cooldownKey: nil, bypassCooldown: true)
            return
        }

        if !transport.connectionOptions.autoReconnect {
            _ = recoveryMachine.cancelByUser()
            cachedJoinToken = nil
            restoreTarget = nil
            mediaPlaneState = .disconnected
            let clientError = MumboClientError.fromDisconnectReason(reason)
            lastClientError = clientError
            let message = clientError.errorDescription ?? reason.userFacingMessage ?? "Voice connection lost (auto-reconnect disabled)."
            recordEvent(
                type: "media_disconnected_auto_reconnect_disabled",
                summary: message,
                data: ["reason": .string(String(describing: reason)), "error_code": .string(clientError.code)]
            )
            emitNotice(message, type: .info, cooldownKey: nil, bypassCooldown: true)
            return
        }

        if reason.requiresTokenRefresh {
            mediaPlaneState = .refreshingToken
            recordEvent(type: "media_token_refresh_started", summary: "Refreshing expired voice token")
            emitNotice(reason.userFacingMessage ?? "Refreshing voice credentials…", type: .info, cooldownKey: "token_refresh")
            reconnectTask = Task { @MainActor [weak self] in
                await self?.recoverWithTokenRefresh(
                    requestGeneration: requestGen,
                    reconnectGeneration: reconnectGen
                )
            }
            return
        }

        let effect = recoveryMachine.didDisconnect(
            reason: reason,
            generation: recoveryMachine.currentGeneration,
            isNetworkAvailable: isNetworkAvailable,
            jitterUnit: jitterProvider(),
            disconnectedAt: nowProvider()
        )
        applyRecoveryEffect(
            effect,
            requestGeneration: requestGen,
            reconnectGeneration: reconnectGen
        )
    }

    private func applyRecoveryEffect(
        _ effect: MumboRecoveryEffect,
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) {
        guard generations.matchesConnectionRequest(requestGeneration),
              generations.matchesReconnect(reconnectGeneration) else {
            return
        }
        switch effect {
        case .none:
            break
        case .pauseForCredentialUnlock:
            // Preserve restoreTarget, identity, and cachedJoinToken; never downgrade to anonymous.
            mediaPlaneState = .reconnecting(attempt: currentReconnectAttempt(), nextRetryAt: nil)
            recordEvent(
                type: "media_paused_credential_locked",
                summary: "Secure storage locked; reconnect paused to preserve identity"
            )
            emitNotice(
                MumboDisconnectReason.credentialStoreLocked.userFacingMessage
                    ?? "Waiting for secure storage to unlock before reconnecting.",
                type: .info,
                cooldownKey: "credential_store_locked"
            )
        case .cancelPendingRetry:
            if case .pausedOffline = recoveryMachine.state {
                mediaPlaneState = .reconnecting(attempt: currentReconnectAttempt(), nextRetryAt: nil)
                recordEvent(type: "media_paused_offline", summary: "Waiting for network path recovery")
                emitNotice("Offline — waiting for network to reconnect voice.", type: .info, cooldownKey: "media_offline")
            }
        case let .scheduleRetry(delaySeconds, attempt, machineGen):
            let retryAt = nowProvider().addingTimeInterval(delaySeconds)
            mediaPlaneState = .reconnecting(attempt: attempt, nextRetryAt: retryAt)
            recordEvent(
                type: "media_reconnect_scheduled",
                summary: "Retry \(attempt) in \(String(format: "%.2f", delaySeconds))s",
                data: [
                    "attempt": .int(attempt),
                    "delay_seconds": .double(delaySeconds)
                ]
            )
            emitNotice("Voice connection lost; retrying…", type: .info, cooldownKey: "media_reconnecting")
            let sleepProvider = self.sleepProvider
            let sleepMs = max(0, Int((delaySeconds * 1000.0).rounded()))
            reconnectTask = Task { @MainActor [weak self] in
                if sleepMs > 0 {
                    do {
                        if let sleepProvider {
                            try await sleepProvider(.milliseconds(sleepMs))
                        } else {
                            try await Task.sleep(for: .milliseconds(sleepMs))
                        }
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled, let self else { return }
                guard self.generations.matchesConnectionRequest(requestGeneration),
                      self.generations.matchesReconnect(reconnectGeneration),
                      self.mediaPlaneState != .sdkReconnecting else {
                    return
                }
                _ = self.recoveryMachine.retryTimerFired(generation: machineGen)
                await self.attemptRecoveryReconnect(
                    requestGeneration: requestGeneration,
                    reconnectGeneration: reconnectGeneration
                )
            }
        case .attemptConnect:
            startImmediateRecoveryAttempt(
                requestGeneration: requestGeneration,
                reconnectGeneration: reconnectGeneration
            )
        case let .surfaceTerminalFailure(reason):
            cachedJoinToken = nil
            restoreTarget = nil
            mediaPlaneState = .disconnected
            let clientError = MumboClientError.fromDisconnectReason(reason)
            lastClientError = clientError
            let message = clientError.errorDescription ?? reason.userFacingMessage ?? "Unable to reconnect to voice channel."
            recordEvent(
                type: "media_reconnect_exhausted",
                summary: message,
                data: ["reason": .string(String(describing: reason)), "error_code": .string(clientError.code)]
            )
            emitNotice(message, type: .error, cooldownKey: nil, bypassCooldown: true)
        }
    }

    private func startImmediateRecoveryAttempt(
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) {
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.attemptRecoveryReconnect(
                requestGeneration: requestGeneration,
                reconnectGeneration: reconnectGeneration
            )
        }
    }

    private func attemptRecoveryReconnect(
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) async {
        guard generations.matchesConnectionRequest(requestGeneration),
              generations.matchesReconnect(reconnectGeneration),
              mediaPlaneState != .sdkReconnecting else {
            return
        }

        if let cached = cachedJoinToken {
            do {
                try await connect(
                    using: cached,
                    requestGeneration: requestGeneration,
                    isRecovery: true,
                    expectedReconnectGeneration: reconnectGeneration
                )
                return
            } catch {
                guard !Task.isCancelled,
                      generations.matchesConnectionRequest(requestGeneration),
                      generations.matchesReconnect(reconnectGeneration) else { return }
                if let apiError = error as? MumboAPIError,
                   case let .httpError(statusCode, code, message) = apiError {
                    let classified = MumboDisconnectReason.classifyControlPlaneError(
                        statusCode: statusCode,
                        code: code,
                        message: message
                    )
                    if classified.isTerminalStop {
                        handleTransportDisconnected(reason: classified, expectedGeneration: requestGeneration)
                        return
                    }
                    if classified.requiresTokenRefresh {
                        await recoverWithTokenRefresh(
                            requestGeneration: requestGeneration,
                            reconnectGeneration: reconnectGeneration
                        )
                        return
                    }
                }
            }
        }

        await recoverWithTokenRefresh(
            requestGeneration: requestGeneration,
            reconnectGeneration: reconnectGeneration
        )
    }

    private func recoverWithTokenRefresh(
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) async {
        guard !Task.isCancelled,
              generations.matchesConnectionRequest(requestGeneration),
              generations.matchesReconnect(reconnectGeneration),
              let apiClient,
              let targetChannelID = restoreTarget?.channelID ?? selectedChannelID,
              let activeIdentity = identity else {
            mediaPlaneState = .disconnected
            return
        }

        mediaPlaneState = .refreshingToken
        let request = JoinTokenRequest(
            identity: activeIdentity,
            displayName: restoreTarget?.displayName ?? cachedDisplayName
        )

        let tokenToConnect: JoinTokenResponse
        var fellBackToRoot = false
        do {
            tokenToConnect = try await fetchRefreshedToken(
                client: apiClient,
                channelID: targetChannelID,
                request: request
            )
        } catch let MumboAPIError.httpError(statusCode, code, message) {
            guard !Task.isCancelled,
                  generations.matchesConnectionRequest(requestGeneration),
                  generations.matchesReconnect(reconnectGeneration) else {
                return
            }
            let classified = MumboDisconnectReason.classifyControlPlaneError(
                statusCode: statusCode,
                code: code,
                message: message
            )
            // Classify terminal stops (e.g., 409 identity_in_use, 403 channel_full) before root fallback.
            if classified.isTerminalStop {
                handleTransportDisconnected(reason: classified, expectedGeneration: requestGeneration)
                return
            }
            let rootChannelID = serverInfo?.rootChannelID ?? "root"
            if (statusCode == 403 || statusCode == 404) && targetChannelID != rootChannelID {
                do {
                    tokenToConnect = try await fetchRefreshedToken(
                        client: apiClient,
                        channelID: rootChannelID,
                        request: request
                    )
                    fellBackToRoot = true
                } catch let MumboAPIError.httpError(fbStatus, fbCode, fbMessage) {
                    guard !Task.isCancelled,
                          generations.matchesConnectionRequest(requestGeneration),
                          generations.matchesReconnect(reconnectGeneration) else {
                        return
                    }
                    let fbClassified = MumboDisconnectReason.classifyControlPlaneError(
                        statusCode: fbStatus,
                        code: fbCode,
                        message: fbMessage
                    )
                    if fbClassified.isTerminalStop {
                        handleTransportDisconnected(reason: fbClassified, expectedGeneration: requestGeneration)
                        return
                    }
                    scheduleRetryAfterRecoveryFailure(
                        reason: fbClassified.isRetryable ? fbClassified : .serverUnavailable,
                        requestGeneration: requestGeneration,
                        reconnectGeneration: reconnectGeneration
                    )
                    return
                } catch {
                    guard !Task.isCancelled,
                          generations.matchesConnectionRequest(requestGeneration),
                          generations.matchesReconnect(reconnectGeneration) else {
                        return
                    }
                    scheduleRetryAfterRecoveryFailure(
                        reason: .networkLoss,
                        requestGeneration: requestGeneration,
                        reconnectGeneration: reconnectGeneration
                    )
                    return
                }
            } else {
                scheduleRetryAfterRecoveryFailure(
                    reason: classified.isRetryable ? classified : .serverUnavailable,
                    requestGeneration: requestGeneration,
                    reconnectGeneration: reconnectGeneration
                )
                return
            }
        } catch {
            guard !Task.isCancelled,
                  generations.matchesConnectionRequest(requestGeneration),
                  generations.matchesReconnect(reconnectGeneration) else {
                return
            }
            scheduleRetryAfterRecoveryFailure(
                reason: .networkLoss,
                requestGeneration: requestGeneration,
                reconnectGeneration: reconnectGeneration
            )
            return
        }

        guard !Task.isCancelled,
              generations.matchesConnectionRequest(requestGeneration),
              generations.matchesReconnect(reconnectGeneration) else {
            return
        }

        do {
            try await connect(
                using: tokenToConnect,
                requestGeneration: requestGeneration,
                isRecovery: true,
                expectedReconnectGeneration: reconnectGeneration
            )
            if fellBackToRoot,
               generations.matchesConnectionRequest(requestGeneration),
               generations.matchesReconnect(reconnectGeneration) {
                emitNotice(
                    "Previous channel unavailable; rejoined \(tokenToConnect.channelID).",
                    type: .info,
                    cooldownKey: nil,
                    bypassCooldown: true
                )
            }
        } catch {
            guard !Task.isCancelled,
                  generations.matchesConnectionRequest(requestGeneration),
                  generations.matchesReconnect(reconnectGeneration) else {
                return
            }
            let retryReason: MumboDisconnectReason
            if let apiError = error as? MumboAPIError,
               case let .httpError(statusCode, code, message) = apiError {
                let classified = MumboDisconnectReason.classifyControlPlaneError(
                    statusCode: statusCode,
                    code: code,
                    message: message
                )
                if classified.isTerminalStop {
                    handleTransportDisconnected(reason: classified, expectedGeneration: requestGeneration)
                    return
                }
                retryReason = classified.isRetryable ? classified : .serverUnavailable
            } else {
                retryReason = .networkLoss
            }
            scheduleRetryAfterRecoveryFailure(
                reason: retryReason,
                requestGeneration: requestGeneration,
                reconnectGeneration: reconnectGeneration
            )
        }
    }

    private func scheduleRetryAfterRecoveryFailure(
        reason: MumboDisconnectReason,
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) {
        let nextEffect = recoveryMachine.didDisconnect(
            reason: reason,
            generation: recoveryMachine.currentGeneration,
            isNetworkAvailable: isNetworkAvailable,
            jitterUnit: jitterProvider(),
            disconnectedAt: nowProvider()
        )
        applyRecoveryEffect(
            nextEffect,
            requestGeneration: requestGeneration,
            reconnectGeneration: reconnectGeneration
        )
    }

    private func fetchRefreshedToken(
        client: MumboAPIClient,
        channelID: String,
        request: JoinTokenRequest
    ) async throws -> JoinTokenResponse {
        if let tokenRefreshProvider {
            return try await tokenRefreshProvider(client, channelID, request)
        }
        return try await client.refreshJoinToken(channelID: channelID, request: request)
    }

    private func scheduleProactiveTokenRefresh(
        for joinToken: JoinTokenResponse,
        requestGeneration: UInt64,
        reconnectGeneration: UInt64
    ) {
        tokenRefreshTask?.cancel()
        tokenRefreshTask = nil
        guard let apiClient,
              let schedule = MumboTokenRefreshSchedule.compute(
                  expiresAt: joinToken.expiresAt,
                  serverTime: joinToken.serverTime,
                  localNow: nowProvider()
              ) else {
            return
        }
        let sleepProvider = self.sleepProvider
        let delayMs = max(0, Int((schedule.refreshAfterSeconds * 1000.0).rounded()))
        let channelID = joinToken.channelID
        let req = JoinTokenRequest(identity: joinToken.identity, displayName: joinToken.displayName)
        tokenRefreshTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                do {
                    if let sleepProvider {
                        try await sleepProvider(.milliseconds(delayMs))
                    } else {
                        try await Task.sleep(for: .milliseconds(delayMs))
                    }
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            guard self.generations.matchesConnectionRequest(requestGeneration),
                  self.generations.matchesReconnect(reconnectGeneration),
                  self.mediaPlaneState.isVoiceActive else {
                return
            }
            do {
                let refreshed = try await self.fetchRefreshedToken(
                    client: apiClient,
                    channelID: channelID,
                    request: req
                )
                guard !Task.isCancelled,
                      self.generations.matchesConnectionRequest(requestGeneration),
                      self.generations.matchesReconnect(reconnectGeneration) else {
                    return
                }
                self.cachedJoinToken = refreshed
                self.recordEvent(
                    type: "token_proactively_refreshed",
                    summary: channelID,
                    data: ["channel_id": .string(channelID)]
                )
                self.scheduleProactiveTokenRefresh(
                    for: refreshed,
                    requestGeneration: requestGeneration,
                    reconnectGeneration: reconnectGeneration
                )
            } catch {
                // Silent failure; reconnect flow will request a fresh token on actual disconnect.
            }
        }
    }

    private func restoreDesiredAudioFlags(wasMuted: Bool, wasDeafened: Bool) async throws {
        if wasDeafened {
            try await transport.setDeafened(true)
        } else {
            try await transport.setDeafened(false)
            try await transport.setMuted(wasMuted)
        }
        lastDesiredMuted = transport.isMuted
        lastDesiredDeafened = transport.isDeafened
    }

    private func cancelRecoveryTasks() {
        reconnectTask?.cancel()
        reconnectTask = nil
        tokenRefreshTask?.cancel()
        tokenRefreshTask = nil
    }

    private func currentReconnectAttempt() -> Int {
        if case let .reconnecting(attempt, _, _, _) = recoveryMachine.state {
            return attempt
        }
        if case let .reconnecting(attempt, _) = mediaPlaneState {
            return attempt
        }
        return 1
    }

    private func emitNotice(
        _ message: String,
        type: MumboToastType,
        cooldownKey: String?,
        bypassCooldown: Bool = false
    ) {
        if !bypassCooldown, let cooldownKey {
            guard toastCooldown.shouldEmit(key: cooldownKey, now: nowProvider()) else {
                return
            }
        }
        lastNotice = message
        onNotice?(message, type, bypassCooldown)
        if let boundStore {
            boundStore.showToast(
                message,
                type: type,
                cooldownKey: bypassCooldown ? nil : cooldownKey
            )
        }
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
        lastDesiredMuted = transport.isMuted
        lastDesiredDeafened = transport.isDeafened
        if let current = restoreTarget {
            restoreTarget = MumboSessionRestoreTarget(
                canonicalServerURL: current.canonicalServerURL,
                channelID: current.channelID,
                displayName: current.displayName,
                wasMuted: lastDesiredMuted,
                wasDeafened: lastDesiredDeafened
            )
        }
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
        lastDesiredMuted = transport.isMuted
        lastDesiredDeafened = transport.isDeafened
        if let current = restoreTarget {
            restoreTarget = MumboSessionRestoreTarget(
                canonicalServerURL: current.canonicalServerURL,
                channelID: current.channelID,
                displayName: current.displayName,
                wasMuted: lastDesiredMuted,
                wasDeafened: lastDesiredDeafened
            )
        }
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

        var metadata: [String: String] = [:]
        if let data {
            for (key, value) in data {
                switch value {
                case let .string(s): metadata[key] = s
                case let .int(i): metadata[key] = String(i)
                case let .double(d): metadata[key] = String(d)
                case let .bool(b): metadata[key] = String(b)
                default: break
                }
            }
        }
        let category: MumboLogCategory
        if type.hasPrefix("audio_")
            || type == "transmit_mode_changed"
            || type.hasPrefix("loopback_")
            || type == "participant_audio_updated" {
            category = .audio
        } else if type == "connected" || type == "disconnected" || type == "rpc_simulated" {
            category = .transport
        } else if type.hasPrefix("mcp_") || type == "session_initialized" {
            category = .mcp
        } else {
            category = .session
        }
        _ = recordDiagnosticsLog(
            level: .info,
            category: category,
            message: "\(type): \(summary)",
            metadata: metadata
        )
    }

    public func audioHealthJSON() -> JSONValue {
        func sanitizeNonNegative(_ value: Double) -> Double {
            value.isFinite && value >= 0.0 ? value : 0.0
        }
        func encodeLatency(_ snapshot: MumboAudioLatencyHistogramSnapshot) -> JSONValue {
            var buckets = Array(repeating: JSONValue.int(0), count: MumboAudioLatencyHistogram.bucketCount)
            for idx in 0..<min(snapshot.buckets.count, MumboAudioLatencyHistogram.bucketCount) {
                buckets[idx] = .int(Int(clamping: snapshot.buckets[idx]))
            }
            let p95 = sanitizeNonNegative(snapshot.p95Microseconds)
            let p99 = max(p95, sanitizeNonNegative(snapshot.p99Microseconds))
            return .object([
                "sample_count": .int(Int(clamping: snapshot.sampleCount)),
                "avg_us": .double(sanitizeNonNegative(snapshot.avgMicroseconds)),
                "max_us": .double(sanitizeNonNegative(snapshot.maxMicroseconds)),
                "p95_us": .double(p95),
                "p99_us": .double(p99),
                "buckets": .array(buckets)
            ])
        }
        func encodeWatchdog(_ w: MumboAudioWatchdogSnapshot) -> JSONValue {
            let dirs = w.stalledDirections.map { JSONValue.string($0.rawValue) }
            return .object([
                "is_active": .bool(w.isActive),
                "is_monitoring": .bool(w.isMonitoring),
                "stall_threshold_ms": .int(Int(clamping: w.stallThresholdMs)),
                "stalled_directions": .array(dirs),
                "backoff_attempt": .int(w.backoffAttempt),
                "next_recovery_allowed_in_ms": .int(Int(clamping: w.nextRecoveryAllowedInMs)),
                "alert_emitted": .bool(w.alertEmitted),
                "input_ms_since_last_callback": w.inputMsSinceLastCallback.map { .int(Int(clamping: $0)) } ?? .null,
                "output_ms_since_last_callback": w.outputMsSinceLastCallback.map { .int(Int(clamping: $0)) } ?? .null
            ])
        }

        let joinTimingJSON: JSONValue = transport.lastJoinTimingSnapshot?.jsonValue() ?? .null

        if let snapshot = currentAudioHealth {
            return .object([
                "available": .bool(true),
                "connection_state": connectionStateJSON(),
                "watchdog": encodeWatchdog(snapshot.watchdog),
                "latency": .object([
                    "input": encodeLatency(snapshot.inputLatency),
                    "output": encodeLatency(snapshot.outputLatency)
                ]),
                "join_timing": joinTimingJSON,
                "updated_at": .string(snapshot.updatedAt)
            ])
        }

        return .object([
            "available": .bool(false),
            "connection_state": connectionStateJSON(),
            "watchdog": encodeWatchdog(.idle),
            "latency": .object([
                "input": encodeLatency(.empty),
                "output": encodeLatency(.empty)
            ]),
            "join_timing": joinTimingJSON,
            "updated_at": .string(MediaQoSSnapshot.iso8601Now())
        ])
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
            "participant_audio": .object(participantAudio.mapValues(JSONValue.object)),
            "loopback": loopbackStatus.jsonValue()
        ])
    }

    public func stateSnapshotJSON() -> JSONValue {
        .object([
            "platform": .string(platform),
            "server_url": apiClient.map { .string($0.baseURL.absoluteString) } ?? .null,
            "connection_state": connectionStateJSON(),
            "control_plane_state": controlPlaneState.jsonValue(formatter: isoFormatter),
            "media_plane_state": mediaPlaneState.jsonValue(formatter: isoFormatter),
            "is_voice_active": .bool(isVoiceActive),
            "is_fully_connected": .bool(isFullyConnected),
            "split_brain": .string(connectionHealth.splitBrainLabel),
            "selected_channel_id": selectedChannelID.map(JSONValue.string) ?? .null,
            "identity": identity.map(JSONValue.string) ?? .null,
            "is_muted": .bool(isMuted),
            "is_deafened": .bool(isDeafened),
            "transmit_mode": .string(transmitMode),
            "is_transmitting": .bool(isTransmitting),
            "loopback": loopbackStatus.jsonValue(),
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
