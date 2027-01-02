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

    // Canonical Client MCP v2 state
    private var channelChatRecords: [MCPMessageRecord] = []
    private var directMessageRecordsByPeer: [String: [MCPMessageRecord]] = [:]
    private var directPeerReceiptsByPeer: [String: String] = [:]
    private var channelTypersByID: [String: Set<String>] = [:]
    private var directTypersByPeer: [String: Set<String>] = [:]
    private var channelReadCursorsByID: [String: String] = [:]
    private var directReadCursorsByPeer: [String: String] = [:]
    private var channelUnreadCounts: [String: Int] = [:]
    private var channelUnreadMentionCounts: [String: Int] = [:]
    private var directUnreadCounts: [String: Int] = [:]
    private var pendingNotificationDestinationJSON: JSONValue?
    private var socialRelationsByIdentity: [String: MCPSocialRelation] = [:]
    public private(set) var ignoredIdentities: Set<String> = []
    public private(set) var pinnedChannelIDs: Set<String> = []
    public private(set) var hiddenChannelIDs: Set<String> = []
    public private(set) var showHiddenChannels: Bool = false
    public private(set) var voiceAIState = MCPVoiceAIState()
    private var mcpLoopbackGain: Double = 1.0
    public private(set) var stageLayoutMode: String = "hidden"
    public private(set) var focusedStreamID: String?
    private var liveStageStreamsByID: [String: MCPLiveStageStream] = [:]
    private var nextDirectMessageID: UInt64 = 1

    private var recoveryMachine: MumboConnectionRecoveryMachine
    private var networkPathGate = MumboNetworkPathRecoveryGate(minTriggerIntervalSeconds: 1.0)
    private let nowProvider: @Sendable () -> Date
    private let sleepProvider: (@Sendable (Duration) async throws -> Void)?
    private let jitterProvider: @Sendable () -> Double
    private let tokenRefreshProvider: (@Sendable (MumboAPIClient, String, JoinTokenRequest) async throws -> JoinTokenResponse)?
    private var cachedJoinToken: JoinTokenResponse?
    private var cachedDisplayName: String = ""
    public var preferredAudioMixMode: MumboDownlinkAudioMode = .mixed
    private var effectivePreferredAudioMixMode: MumboDownlinkAudioMode {
        boundStore?.preferences.downlinkAudioMode ?? preferredAudioMixMode
    }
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
    private var extendedStoreBindings: Set<AnyCancellable> = []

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
    /// `apiClient`, `serverInfo`, `channels`, `selectedChannelID`, `identity`,
    /// DMs, unread/mention counts, social preferences, channel pin/hide preferences,
    /// loopback status, Live Stage, and Voice AI / ducking / TTS preferences.
    public func bind(to store: MumboSessionStore, preferences: MumboPreferencesStore? = nil) {
        unbindStore()
        boundStore = store
        let resolvedPreferences = preferences ?? store.preferences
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

        // Initial synchronous snapshot of live v2 state.
        syncDirectMessages(
            directMessagesByPeer: store.directMessagesByPeer,
            directPeerReceiptsByPeer: store.directPeerReceiptsByPeer
        )
        syncUnreadCounts(
            unreadCountsByChannel: store.unreadCountsByChannel,
            unreadMentionCountsByChannel: store.unreadMentionCountsByChannel,
            directUnreadCountsByPeer: store.directUnreadCountsByPeer,
            pendingDestination: store.pendingNotificationDestination
        )
        syncTyping(
            channelTyping: store.typingParticipantsByChannel,
            directTyping: store.directTypingParticipantsByPeer
        )
        syncSocialPreferences(
            socialPreferences: store.participantSocialPreferences,
            ignoredIDs: store.ignoredParticipantIDs
        )
        syncChannelPreferences(
            pinnedIDs: store.pinnedChannelIDs,
            hiddenIDs: store.hiddenChannelIDs,
            showHidden: store.showHiddenChannels,
            store: store
        )
        syncLiveStage(
            layoutMode: store.stageLayoutMode,
            focusedTrackID: store.focusedStageTrackID,
            liveStreamsByChannel: store.liveStreamsByChannel
        )
        syncVoiceAI(
            tier: resolvedPreferences.voiceEnhancementTier,
            voiceProcessingEnabled: resolvedPreferences.voiceProcessingEnabled,
            nonDuckingVoiceModeEnabled: resolvedPreferences.nonDuckingVoiceModeEnabled,
            prioritySpeakerDuckingEnabled: resolvedPreferences.prioritySpeakerDuckingEnabled,
            prioritySpeakerDuckFactor: resolvedPreferences.prioritySpeakerDuckFactor,
            ttsEnabled: resolvedPreferences.ttsEnabled
        )

        // Use CombineLatest emitted values directly because @Published fires in willSet.
        Publishers.CombineLatest(
            store.$directMessagesByPeer,
            store.$directPeerReceiptsByPeer
        )
        .dropFirst()
        .sink { [weak self] messagesByPeer, receiptsByPeer in
            self?.syncDirectMessages(
                directMessagesByPeer: messagesByPeer,
                directPeerReceiptsByPeer: receiptsByPeer
            )
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest4(
            store.$unreadCountsByChannel,
            store.$unreadMentionCountsByChannel,
            store.$directUnreadCountsByPeer,
            store.$pendingNotificationDestination
        )
        .dropFirst()
        .sink { [weak self] chUnread, chMention, dmUnread, destination in
            self?.syncUnreadCounts(
                unreadCountsByChannel: chUnread,
                unreadMentionCountsByChannel: chMention,
                directUnreadCountsByPeer: dmUnread,
                pendingDestination: destination
            )
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest(
            store.$typingParticipantsByChannel,
            store.$directTypingParticipantsByPeer
        )
        .dropFirst()
        .sink { [weak self] channelTyping, directTyping in
            self?.syncTyping(channelTyping: channelTyping, directTyping: directTyping)
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest(
            store.$participantSocialPreferences,
            store.$ignoredParticipantIDs
        )
        .dropFirst()
        .sink { [weak self] socialPrefs, ignoredIDs in
            self?.syncSocialPreferences(
                socialPreferences: socialPrefs,
                ignoredIDs: ignoredIDs
            )
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest3(
            store.$pinnedChannelIDs,
            store.$hiddenChannelIDs,
            store.$showHiddenChannels
        )
        .dropFirst()
        .sink { [weak self, weak store] pinnedIDs, hiddenIDs, showHidden in
            self?.syncChannelPreferences(
                pinnedIDs: pinnedIDs,
                hiddenIDs: hiddenIDs,
                showHidden: showHidden,
                store: store
            )
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest3(
            store.$stageLayoutMode,
            store.$focusedStageTrackID,
            store.$liveStreamsByChannel
        )
        .dropFirst()
        .sink { [weak self] layoutMode, focusedTrackID, streamsByChannel in
            self?.syncLiveStage(
                layoutMode: layoutMode,
                focusedTrackID: focusedTrackID,
                liveStreamsByChannel: streamsByChannel
            )
        }
        .store(in: &extendedStoreBindings)

        Publishers.CombineLatest(
            Publishers.CombineLatest3(
                resolvedPreferences.$voiceEnhancementTier,
                resolvedPreferences.$voiceProcessingEnabled,
                resolvedPreferences.$nonDuckingVoiceModeEnabled
            ),
            Publishers.CombineLatest3(
                resolvedPreferences.$prioritySpeakerDuckingEnabled,
                resolvedPreferences.$prioritySpeakerDuckFactor,
                resolvedPreferences.$ttsEnabled
            )
        )
        .dropFirst()
        .sink { [weak self] left, right in
            let (tier, voiceProcessingEnabled, nonDuckingVoiceModeEnabled) = left
            let (duckingEnabled, duckFactor, ttsEnabled) = right
            self?.syncVoiceAI(
                tier: tier,
                voiceProcessingEnabled: voiceProcessingEnabled,
                nonDuckingVoiceModeEnabled: nonDuckingVoiceModeEnabled,
                prioritySpeakerDuckingEnabled: duckingEnabled,
                prioritySpeakerDuckFactor: duckFactor,
                ttsEnabled: ttsEnabled
            )
        }
        .store(in: &extendedStoreBindings)
    }

    public func unbindStore() {
        storeBinding?.cancel()
        storeBinding = nil
        loopbackBinding?.cancel()
        loopbackBinding = nil
        extendedStoreBindings.removeAll()
        boundStore = nil
    }

    /// Updates read-only loopback status exposed through MCP snapshots and emits a redacted
    /// debug event when mode, active flag, or session ID changes.
    public func updateLoopbackStatus(_ status: MumboLoopbackStatus) {
        let previous = loopbackStatus
        loopbackStatus = status
        mcpLoopbackGain = Self.clampDouble(status.gain, min: 0.0, max: 2.0, fallback: mcpLoopbackGain)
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

    private func syncDirectMessages(
        directMessagesByPeer: [String: [MumboChatMessage]],
        directPeerReceiptsByPeer receiptsByPeer: [String: MumboPeerReadReceipt]
    ) {
        var nextRecords: [String: [MCPMessageRecord]] = [:]
        for (peer, messages) in directMessagesByPeer {
            nextRecords[peer] = messages.map { msg in
                MCPMessageRecord(
                    id: msg.serverMessageID ?? msg.id.uuidString,
                    numericID: nil,
                    scope: "direct",
                    channelID: nil,
                    peerIdentity: peer,
                    sender: msg.senderID,
                    text: msg.isDeleted ? "" : msg.body,
                    transportMode: nil,
                    replyToID: msg.replyToID,
                    attachmentIDs: msg.isDeleted ? [] : msg.attachmentIDs,
                    mentionAll: false,
                    mentionIdentities: [],
                    mentionedMe: false,
                    reactionsByEmoji: [:],
                    syncedReactions: msg.reactions.map {
                        MCPReactionSummary(emoji: $0.emoji, count: $0.count, reactedByMe: $0.reactedByMe)
                    },
                    editedAtMs: msg.editedAt.map { Self.epochMilliseconds($0) },
                    deleted: msg.isDeleted,
                    deletedAtMs: msg.deletedAt.map { Self.epochMilliseconds($0) },
                    timestampMs: Self.epochMilliseconds(msg.sentAt),
                    timestampISO8601: isoFormatter.string(from: msg.sentAt)
                )
            }
        }
        directMessageRecordsByPeer = nextRecords
        var nextReceipts: [String: String] = [:]
        for (peer, receipt) in receiptsByPeer {
            nextReceipts[peer] = receipt.lastReadMessageID
        }
        directPeerReceiptsByPeer = nextReceipts
    }

    private func syncUnreadCounts(
        unreadCountsByChannel: [String: Int],
        unreadMentionCountsByChannel: [String: Int],
        directUnreadCountsByPeer: [String: Int],
        pendingDestination: MumboNotificationDestination?
    ) {
        channelUnreadCounts = unreadCountsByChannel
        channelUnreadMentionCounts = unreadMentionCountsByChannel
        directUnreadCounts = directUnreadCountsByPeer
        if let destination = pendingDestination {
            switch destination {
            case let .channel(channelID):
                pendingNotificationDestinationJSON = .object([
                    "scope": .string("channel"),
                    "channel_id": .string(channelID)
                ])
            case let .directMessage(peerIdentity, displayName):
                pendingNotificationDestinationJSON = .object([
                    "scope": .string("direct"),
                    "peer_identity": .string(peerIdentity),
                    "display_name": .string(displayName)
                ])
            }
        } else {
            pendingNotificationDestinationJSON = nil
        }
    }

    private func syncTyping(
        channelTyping: [String: [TypingParticipant]],
        directTyping: [String: [TypingParticipant]]
    ) {
        var nextChannel: [String: Set<String>] = [:]
        for (channelID, participants) in channelTyping {
            let ids = Set(participants.map(\.identity))
            if !ids.isEmpty {
                nextChannel[channelID] = ids
            }
        }
        channelTypersByID = nextChannel

        var nextDirect: [String: Set<String>] = [:]
        for (peer, participants) in directTyping {
            let ids = Set(participants.map(\.identity))
            if !ids.isEmpty {
                nextDirect[peer] = ids
            }
        }
        directTypersByPeer = nextDirect
    }

    private func syncSocialPreferences(
        socialPreferences: [String: ParticipantSocialPreference],
        ignoredIDs: Set<String>
    ) {
        var allIDs = Set(socialPreferences.keys)
        allIDs.formUnion(ignoredIDs)
        var nextRelations: [String: MCPSocialRelation] = [:]
        var nextIgnored = Set<String>()
        for targetID in allIDs {
            let pref = socialPreferences[targetID] ?? .default
            let isFriend = pref.isFriend
            let isIgnored = pref.isIgnored || ignoredIDs.contains(targetID)
            let note = pref.note
            let existingAlias = socialRelationsByIdentity[targetID]?.alias
            if isIgnored {
                nextIgnored.insert(targetID)
            }
            nextRelations[targetID] = MCPSocialRelation(
                identity: targetID,
                isFriend: isFriend,
                isIgnored: isIgnored,
                alias: existingAlias,
                note: note
            )
        }
        socialRelationsByIdentity = nextRelations
        ignoredIdentities = nextIgnored
    }

    private func syncChannelPreferences(
        pinnedIDs: Set<String>,
        hiddenIDs: Set<String>,
        showHidden: Bool,
        store: MumboSessionStore?
    ) {
        var pinned = pinnedIDs
        var hidden = hiddenIDs
        if let store {
            for ch in store.channels {
                if store.isChannelPinned(ch.id) {
                    pinned.insert(ch.id)
                }
                if store.isChannelHidden(ch.id) {
                    hidden.insert(ch.id)
                }
            }
        }
        pinnedChannelIDs = pinned
        hiddenChannelIDs = hidden
        showHiddenChannels = showHidden
    }

    private func syncLiveStage(
        layoutMode: LiveStageLayoutMode,
        focusedTrackID: String?,
        liveStreamsByChannel: [String: [LiveStream]]
    ) {
        switch layoutMode {
        case .hidden:
            stageLayoutMode = "hidden"
        case .inline:
            stageLayoutMode = "grid"
        case .theatre, .fullscreen, .pip:
            stageLayoutMode = "spotlight"
        }
        focusedStreamID = focusedTrackID
        var nextStreams: [String: MCPLiveStageStream] = [:]
        for (_, streams) in liveStreamsByChannel {
            for stream in streams {
                // Security invariant: never project or expose WHIP stream keys or ingest URLs.
                let mappedStatus: String
                switch stream.status {
                case .live:
                    mappedStatus = "live"
                case .pending, .buffering:
                    mappedStatus = "pending"
                case .ending, .error:
                    mappedStatus = "ended"
                }
                nextStreams[stream.streamID] = MCPLiveStageStream(
                    id: stream.streamID,
                    participantIdentity: stream.participantIdentity,
                    source: stream.source.rawValue,
                    title: stream.displayTitle,
                    status: mappedStatus
                )
            }
        }
        liveStageStreamsByID = nextStreams
    }

    public func syncVoiceAI(from preferences: MumboPreferencesStore) {
        syncVoiceAI(
            tier: preferences.voiceEnhancementTier,
            voiceProcessingEnabled: preferences.voiceProcessingEnabled,
            nonDuckingVoiceModeEnabled: preferences.nonDuckingVoiceModeEnabled,
            prioritySpeakerDuckingEnabled: preferences.prioritySpeakerDuckingEnabled,
            prioritySpeakerDuckFactor: preferences.prioritySpeakerDuckFactor,
            ttsEnabled: preferences.ttsEnabled
        )
    }

    private func syncVoiceAI(
        tier: VoiceEnhancementTier,
        voiceProcessingEnabled: Bool,
        nonDuckingVoiceModeEnabled: Bool,
        prioritySpeakerDuckingEnabled: Bool,
        prioritySpeakerDuckFactor: Double,
        ttsEnabled: Bool
    ) {
        let mappedTier: String
        let mappedBVC: String
        let rnnoiseEnabled: Bool
        switch tier {
        case .off:
            mappedTier = "off"
            mappedBVC = "off"
            rnnoiseEnabled = false
        case .standard:
            mappedTier = "standard"
            mappedBVC = "off"
            rnnoiseEnabled = true
        case .studioAI:
            mappedTier = "enhanced"
            mappedBVC = "low"
            rnnoiseEnabled = false
        case .voiceLockBVC:
            mappedTier = "enhanced"
            mappedBVC = "medium"
            rnnoiseEnabled = false
        case .voiceIsolationProTSE:
            mappedTier = "ultra"
            mappedBVC = "high"
            rnnoiseEnabled = false
        }
        let aecMode: String
        if !voiceProcessingEnabled {
            aecMode = "off"
        } else if nonDuckingVoiceModeEnabled {
            aecMode = "software_aec3"
        } else {
            aecMode = "system"
        }
        let duckFactor = Self.clampDouble(prioritySpeakerDuckFactor, min: 0.0, max: 1.0, fallback: 0.35)
        let runtimeActive = mappedTier != "off" || rnnoiseEnabled
        voiceAIState = MCPVoiceAIState(
            tier: mappedTier,
            bvcLevel: mappedBVC,
            aecMode: aecMode,
            rnnoiseEnabled: rnnoiseEnabled,
            priorityDuckingEnabled: prioritySpeakerDuckingEnabled,
            duckFactor: duckFactor,
            ttsEnabled: ttsEnabled,
            runtimeActive: runtimeActive,
            fallbackReason: voiceAIState.fallbackReason
        )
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
                metadata: metadata,
                preferredAudioMixMode: effectivePreferredAudioMixMode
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
            displayName: restoreTarget?.displayName ?? cachedDisplayName,
            preferredAudioMixMode: effectivePreferredAudioMixMode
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
        let identity = joinToken.identity
        let displayName = joinToken.displayName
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
            // Dynamically read the latest preferred downlink audio mode AFTER sleep so live
            // in-room mixed <-> direct hot-switches are never overwritten by a stale refresh request.
            let req = JoinTokenRequest(
                identity: identity,
                displayName: displayName,
                preferredAudioMixMode: self.effectivePreferredAudioMixMode
            )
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

    public func sendChat(
        channelID: String?,
        text: String,
        sender: String?,
        transportMode: String,
        replyToID: String? = nil,
        attachmentIDs: [String] = [],
        mentionAll: Bool = false,
        mentionIdentities: [String] = []
    ) -> [String: JSONValue] {
        let resolvedChannel = channelID.flatMap { $0.isEmpty ? nil : $0 } ?? selectedChannelID ?? "root"
        let currentActor = currentActorIdentity()
        let resolvedSender = sender.flatMap { $0.isEmpty ? nil : $0 } ?? currentActor
        let now = nowProvider()
        let tsMs = Self.epochMilliseconds(now)
        let tsISO = isoFormatter.string(from: now)
        let numericID = Int(nextChatID)
        let cleanedReply = replyToID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMentions = mentionIdentities
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let mentionedMe = mentionAll || normalizedMentions.contains(currentActor)
        let record = MCPMessageRecord(
            id: String(numericID),
            numericID: numericID,
            scope: "channel",
            channelID: resolvedChannel,
            peerIdentity: nil,
            sender: resolvedSender,
            text: text,
            transportMode: transportMode,
            replyToID: (cleanedReply?.isEmpty == false) ? cleanedReply : nil,
            attachmentIDs: attachmentIDs,
            mentionAll: mentionAll,
            mentionIdentities: normalizedMentions,
            mentionedMe: mentionedMe,
            reactionsByEmoji: [:],
            syncedReactions: nil,
            editedAtMs: nil,
            deleted: false,
            deletedAtMs: nil,
            timestampMs: tsMs,
            timestampISO8601: tsISO
        )
        nextChatID += 1
        if channelChatRecords.count >= Self.maxEventLogCapacity {
            channelChatRecords.removeFirst()
        }
        channelChatRecords.append(record)
        let msg = record.toJSONDictionary(currentIdentity: currentActor)
        if chatMessages.count >= Self.maxEventLogCapacity {
            chatMessages.removeFirst()
        }
        chatMessages.append(msg)
        if resolvedSender != currentActor && resolvedChannel != selectedChannelID {
            channelUnreadCounts[resolvedChannel, default: 0] += 1
            if mentionedMe {
                channelUnreadMentionCounts[resolvedChannel, default: 0] += 1
            }
        }
        recordEvent(
            type: "chat_sent",
            summary: resolvedChannel,
            data: [
                "channel_id": .string(resolvedChannel),
                "transport_mode": .string(transportMode),
                "message_id": .string(record.id)
            ]
        )
        return msg
    }

    // MARK: - Canonical Client MCP v2 State & Mutations

    public var totalDMCount: Int {
        directMessageRecordsByPeer.values.reduce(0) { $0 + $1.count }
    }

    public var totalUnreadCount: Int {
        channelUnreadCounts.values.reduce(0, +) + directUnreadCounts.values.reduce(0, +)
    }

    public var totalUnreadMentionCount: Int {
        channelUnreadMentionCounts.values.reduce(0, +)
    }

    public var totalUnreadBadgeCount: Int {
        totalUnreadMentionCount + directUnreadCounts.values.reduce(0, +)
    }

    public func currentActorIdentity() -> String {
        if let id = identity?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        return "local"
    }

    public func sendDirectMessage(
        peerIdentity: String,
        text: String,
        sender: String? = nil,
        replyToID: String? = nil,
        attachmentIDs: [String] = []
    ) -> JSONValue {
        let currentActor = currentActorIdentity()
        let resolvedSender = sender.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? currentActor
        let now = nowProvider()
        let tsMs = Self.epochMilliseconds(now)
        let tsISO = isoFormatter.string(from: now)
        let cleanedReply = replyToID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = MCPMessageRecord(
            id: "dm-\(nextDirectMessageID)",
            numericID: nil,
            scope: "direct",
            channelID: nil,
            peerIdentity: peerIdentity,
            sender: resolvedSender,
            text: text,
            transportMode: nil,
            replyToID: (cleanedReply?.isEmpty == false) ? cleanedReply : nil,
            attachmentIDs: attachmentIDs,
            mentionAll: false,
            mentionIdentities: [],
            mentionedMe: false,
            reactionsByEmoji: [:],
            syncedReactions: nil,
            editedAtMs: nil,
            deleted: false,
            deletedAtMs: nil,
            timestampMs: tsMs,
            timestampISO8601: tsISO
        )
        nextDirectMessageID += 1
        var list = directMessageRecordsByPeer[peerIdentity] ?? []
        if list.count >= Self.maxEventLogCapacity {
            list.removeFirst()
        }
        list.append(record)
        directMessageRecordsByPeer[peerIdentity] = list
        if resolvedSender != currentActor {
            directUnreadCounts[peerIdentity, default: 0] += 1
        }
        let dmCount = totalDMCount
        // Security invariant: never include DM message body in event summary/data.
        recordEvent(
            type: "dm_sent",
            summary: peerIdentity,
            data: [
                "peer_identity": .string(peerIdentity),
                "message_id": .string(record.id),
                "attachment_count": .int(attachmentIDs.count)
            ]
        )
        return .object([
            "message": .object(record.toJSONDictionary(currentIdentity: currentActor)),
            "dm_count": .int(dmCount)
        ])
    }

    public func listDirectMessages(peerIdentity: String? = nil, limit: Int = 50) -> JSONValue {
        let clampedLimit = max(1, min(limit, 200))
        let currentActor = currentActorIdentity()
        if let peer = peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty {
            let messages = directMessageRecordsByPeer[peer] ?? []
            let tail = Array(messages.suffix(clampedLimit))
            var result: [String: JSONValue] = [
                "peer_identity": .string(peer),
                "messages": .array(tail.map { .object($0.toJSONDictionary(currentIdentity: currentActor)) }),
                "count": .int(tail.count),
                "unread_count": .int(directUnreadCounts[peer] ?? 0)
            ]
            if let peerLastRead = directPeerReceiptsByPeer[peer] {
                result["peer_last_read_id"] = .string(peerLastRead)
            }
            return .object(result)
        }
        let peers = Set(directMessageRecordsByPeer.keys)
            .union(directUnreadCounts.keys)
            .union(directPeerReceiptsByPeer.keys)
            .sorted()
        let conversations: [JSONValue] = peers.map { peer in
            let messages = directMessageRecordsByPeer[peer] ?? []
            var item: [String: JSONValue] = [
                "peer_identity": .string(peer),
                "message_count": .int(messages.count),
                "unread_count": .int(directUnreadCounts[peer] ?? 0)
            ]
            if let last = messages.last {
                item["last_message_id"] = .string(last.id)
                item["last_timestamp_ms"] = .int(Int(clamping: last.timestampMs))
            }
            if let peerLastRead = directPeerReceiptsByPeer[peer] {
                item["peer_last_read_id"] = .string(peerLastRead)
            }
            return .object(item)
        }
        return .object([
            "conversations": .array(conversations),
            "count": .int(conversations.count)
        ])
    }

    public func directMessagesResourceJSON() -> JSONValue {
        let currentActor = currentActorIdentity()
        let conversations = listDirectMessages(peerIdentity: nil, limit: 200).objectValue?["conversations"] ?? .array([])
        var messagesByPeer: [String: JSONValue] = [:]
        for peer in directMessageRecordsByPeer.keys.sorted() {
            let msgs = directMessageRecordsByPeer[peer] ?? []
            messagesByPeer[peer] = .array(msgs.map { .object($0.toJSONDictionary(currentIdentity: currentActor)) })
        }
        var activeTypers: [String: JSONValue] = [:]
        for peer in directTypersByPeer.keys.sorted() {
            let typers = (directTypersByPeer[peer] ?? []).sorted()
            if !typers.isEmpty {
                activeTypers[peer] = .array(typers.map(JSONValue.string))
            }
        }
        return .object([
            "conversations": conversations,
            "messages_by_peer": .object(messagesByPeer),
            "active_dm_typers": .object(activeTypers),
            "total_dm_count": .int(totalDMCount)
        ])
    }

    public func editMessage(
        scope: String,
        messageID: String,
        text: String,
        channelID: String?,
        peerIdentity: String?
    ) throws -> JSONValue {
        let currentActor = currentActorIdentity()
        let editedAtMs = Self.epochMilliseconds(nowProvider())
        if scope == "channel" {
            guard let chID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !chID.isEmpty else {
                throw MCPToolError.message("channel_id is required when scope is 'channel'")
            }
            guard let idx = channelChatRecords.firstIndex(where: { $0.channelID == chID && $0.matchesID(messageID) }) else {
                throw MCPToolError.message("message not found")
            }
            if channelChatRecords[idx].deleted {
                throw MCPToolError.message("cannot edit a deleted message")
            }
            channelChatRecords[idx].text = text
            channelChatRecords[idx].editedAtMs = editedAtMs
            let dict = channelChatRecords[idx].toJSONDictionary(currentIdentity: currentActor)
            syncChannelChatLegacyMirror(updatedRecord: channelChatRecords[idx], dict: dict)
            // Security invariant: never include message body in event summary/data.
            recordEvent(
                type: "message_edited",
                summary: "channel:\(chID)",
                data: ["scope": .string("channel"), "channel_id": .string(chID), "message_id": .string(channelChatRecords[idx].id)]
            )
            return .object(["message": .object(dict)])
        } else if scope == "direct" {
            guard let peer = peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty else {
                throw MCPToolError.message("peer_identity is required when scope is 'direct'")
            }
            guard var list = directMessageRecordsByPeer[peer],
                  let idx = list.firstIndex(where: { $0.matchesID(messageID) })
            else {
                throw MCPToolError.message("message not found")
            }
            if list[idx].deleted {
                throw MCPToolError.message("cannot edit a deleted message")
            }
            list[idx].text = text
            list[idx].editedAtMs = editedAtMs
            directMessageRecordsByPeer[peer] = list
            let dict = list[idx].toJSONDictionary(currentIdentity: currentActor)
            recordEvent(
                type: "message_edited",
                summary: "direct:\(peer)",
                data: ["scope": .string("direct"), "peer_identity": .string(peer), "message_id": .string(list[idx].id)]
            )
            return .object(["message": .object(dict)])
        } else {
            throw MCPToolError.message("scope must be 'channel' or 'direct'")
        }
    }

    public func deleteMessage(
        scope: String,
        messageID: String,
        channelID: String?,
        peerIdentity: String?
    ) throws -> JSONValue {
        let currentActor = currentActorIdentity()
        let deletedAtMs = Self.epochMilliseconds(nowProvider())
        if scope == "channel" {
            guard let chID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !chID.isEmpty else {
                throw MCPToolError.message("channel_id is required when scope is 'channel'")
            }
            guard let idx = channelChatRecords.firstIndex(where: { $0.channelID == chID && $0.matchesID(messageID) }) else {
                throw MCPToolError.message("message not found")
            }
            channelChatRecords[idx].applyTombstone(deletedAtMs: deletedAtMs)
            let dict = channelChatRecords[idx].toJSONDictionary(currentIdentity: currentActor)
            syncChannelChatLegacyMirror(updatedRecord: channelChatRecords[idx], dict: dict)
            recordEvent(
                type: "message_deleted",
                summary: "channel:\(chID)",
                data: ["scope": .string("channel"), "channel_id": .string(chID), "message_id": .string(channelChatRecords[idx].id)]
            )
            return .object([
                "message": .object(dict),
                "deleted": .bool(true)
            ])
        } else if scope == "direct" {
            guard let peer = peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty else {
                throw MCPToolError.message("peer_identity is required when scope is 'direct'")
            }
            guard var list = directMessageRecordsByPeer[peer],
                  let idx = list.firstIndex(where: { $0.matchesID(messageID) })
            else {
                throw MCPToolError.message("message not found")
            }
            list[idx].applyTombstone(deletedAtMs: deletedAtMs)
            directMessageRecordsByPeer[peer] = list
            let dict = list[idx].toJSONDictionary(currentIdentity: currentActor)
            recordEvent(
                type: "message_deleted",
                summary: "direct:\(peer)",
                data: ["scope": .string("direct"), "peer_identity": .string(peer), "message_id": .string(list[idx].id)]
            )
            return .object([
                "message": .object(dict),
                "deleted": .bool(true)
            ])
        } else {
            throw MCPToolError.message("scope must be 'channel' or 'direct'")
        }
    }

    public func toggleReaction(
        scope: String,
        messageID: String,
        emoji: String,
        action: String,
        actor: String?,
        channelID: String?,
        peerIdentity: String?
    ) throws -> JSONValue {
        guard !emoji.isEmpty, !emoji.contains("/"), !emoji.contains("\\") else {
            throw MCPToolError.message("emoji must be non-empty and must not contain '/' or '\\'")
        }
        guard action == "add" || action == "remove" else {
            throw MCPToolError.message("action must be 'add' or 'remove'")
        }
        let currentActor = currentActorIdentity()
        let resolvedActor = actor.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? currentActor

        if scope == "channel" {
            guard let chID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !chID.isEmpty else {
                throw MCPToolError.message("channel_id is required when scope is 'channel'")
            }
            guard let idx = channelChatRecords.firstIndex(where: { $0.channelID == chID && $0.matchesID(messageID) }) else {
                throw MCPToolError.message("message not found")
            }
            if channelChatRecords[idx].deleted {
                throw MCPToolError.message("cannot react to a deleted message")
            }
            channelChatRecords[idx].updateReaction(emoji: emoji, actor: resolvedActor, add: action == "add", currentIdentity: currentActor)
            let dict = channelChatRecords[idx].toJSONDictionary(currentIdentity: currentActor)
            syncChannelChatLegacyMirror(updatedRecord: channelChatRecords[idx], dict: dict)
            return .object([
                "message_id": .string(channelChatRecords[idx].id),
                "scope": .string("channel"),
                "emoji": .string(emoji),
                "action": .string(action),
                "reactions": channelChatRecords[idx].reactionsJSON(currentIdentity: currentActor)
            ])
        } else if scope == "direct" {
            guard let peer = peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty else {
                throw MCPToolError.message("peer_identity is required when scope is 'direct'")
            }
            guard var list = directMessageRecordsByPeer[peer],
                  let idx = list.firstIndex(where: { $0.matchesID(messageID) })
            else {
                throw MCPToolError.message("message not found")
            }
            if list[idx].deleted {
                throw MCPToolError.message("cannot react to a deleted message")
            }
            list[idx].updateReaction(emoji: emoji, actor: resolvedActor, add: action == "add", currentIdentity: currentActor)
            directMessageRecordsByPeer[peer] = list
            return .object([
                "message_id": .string(list[idx].id),
                "scope": .string("direct"),
                "emoji": .string(emoji),
                "action": .string(action),
                "reactions": list[idx].reactionsJSON(currentIdentity: currentActor)
            ])
        } else {
            throw MCPToolError.message("scope must be 'channel' or 'direct'")
        }
    }

    public func setTyping(
        scope: String,
        targetID: String,
        isTyping: Bool,
        identity actorIdentity: String?
    ) throws -> JSONValue {
        guard scope == "channel" || scope == "direct" else {
            throw MCPToolError.message("scope must be 'channel' or 'direct'")
        }
        let resolvedActor = actorIdentity.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? currentActorIdentity()

        let activeTypers: [String]
        if scope == "channel" {
            var set = channelTypersByID[targetID] ?? []
            if isTyping {
                set.insert(resolvedActor)
            } else {
                set.remove(resolvedActor)
            }
            if set.isEmpty {
                channelTypersByID.removeValue(forKey: targetID)
            } else {
                channelTypersByID[targetID] = set
            }
            activeTypers = set.sorted()
        } else {
            var set = directTypersByPeer[targetID] ?? []
            if isTyping {
                set.insert(resolvedActor)
            } else {
                set.remove(resolvedActor)
            }
            if set.isEmpty {
                directTypersByPeer.removeValue(forKey: targetID)
            } else {
                directTypersByPeer[targetID] = set
            }
            activeTypers = set.sorted()
        }
        return .object([
            "scope": .string(scope),
            "target_id": .string(targetID),
            "identity": .string(resolvedActor),
            "is_typing": .bool(isTyping),
            "active_typers": .array(activeTypers.map(JSONValue.string))
        ])
    }

    public func markRead(
        scope: String,
        targetID: String,
        lastReadMessageID: String
    ) throws -> JSONValue {
        guard scope == "channel" || scope == "direct" else {
            throw MCPToolError.message("scope must be 'channel' or 'direct'")
        }
        let currentActor = currentActorIdentity()
        let resultCursor: String
        let unreadCount: Int
        let unreadMentionCount: Int

        if scope == "channel" {
            let msgs = channelChatRecords.filter { $0.channelID == targetID }
            resultCursor = Self.advanceReadCursor(
                current: channelReadCursorsByID[targetID],
                requested: lastReadMessageID,
                messages: msgs
            )
            channelReadCursorsByID[targetID] = resultCursor
            if let cursorIdx = msgs.firstIndex(where: { $0.matchesID(resultCursor) }) {
                let after = msgs[(cursorIdx + 1)...].filter { $0.sender != currentActor }
                unreadCount = after.count
                unreadMentionCount = after.filter(\.mentionedMe).count
            } else {
                unreadCount = 0
                unreadMentionCount = 0
            }
            if unreadCount == 0 {
                channelUnreadCounts.removeValue(forKey: targetID)
                channelUnreadMentionCounts.removeValue(forKey: targetID)
            } else {
                channelUnreadCounts[targetID] = unreadCount
                if unreadMentionCount == 0 {
                    channelUnreadMentionCounts.removeValue(forKey: targetID)
                } else {
                    channelUnreadMentionCounts[targetID] = unreadMentionCount
                }
            }
        } else {
            let msgs = directMessageRecordsByPeer[targetID] ?? []
            resultCursor = Self.advanceReadCursor(
                current: directReadCursorsByPeer[targetID],
                requested: lastReadMessageID,
                messages: msgs
            )
            directReadCursorsByPeer[targetID] = resultCursor
            if let cursorIdx = msgs.firstIndex(where: { $0.matchesID(resultCursor) }) {
                unreadCount = msgs[(cursorIdx + 1)...].filter { $0.sender != currentActor }.count
            } else {
                unreadCount = 0
            }
            unreadMentionCount = 0
            if unreadCount == 0 {
                directUnreadCounts.removeValue(forKey: targetID)
            } else {
                directUnreadCounts[targetID] = unreadCount
            }
        }
        return .object([
            "scope": .string(scope),
            "target_id": .string(targetID),
            "last_read_message_id": .string(resultCursor),
            "unread_count": .int(unreadCount),
            "unread_mention_count": .int(unreadMentionCount)
        ])
    }

    public func setSocialRelation(
        identity targetIdentity: String,
        isFriend: Bool?,
        isIgnored: Bool?,
        updateAlias: Bool,
        alias: String?,
        updateNote: Bool,
        note: String?
    ) -> JSONValue {
        var entry = socialRelationsByIdentity[targetIdentity] ?? MCPSocialRelation(identity: targetIdentity)
        if let isFriend {
            entry.isFriend = isFriend
        }
        if let isIgnored {
            entry.isIgnored = isIgnored
        }
        if updateAlias {
            let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.alias = (trimmed?.isEmpty == false) ? trimmed : nil
        }
        if updateNote {
            let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.note = (trimmed?.isEmpty == false) ? trimmed : nil
        }
        socialRelationsByIdentity[targetIdentity] = entry
        if entry.isIgnored {
            ignoredIdentities.insert(targetIdentity)
        } else {
            ignoredIdentities.remove(targetIdentity)
        }
        return entry.jsonValue()
    }

    public func setChannelPreference(
        channelID: String?,
        pinned: Bool?,
        hidden: Bool?,
        showHiddenChannels newShowHidden: Bool?
    ) throws -> JSONValue {
        if (pinned != nil || hidden != nil) && (channelID == nil || channelID?.isEmpty == true) {
            throw MCPToolError.message("channel_id is required when setting pinned or hidden")
        }
        if let chID = channelID, !chID.isEmpty {
            guard channels.contains(where: { $0.id == chID }) else {
                throw MCPToolError.message("unknown channel_id: \(chID)")
            }
            if let pinned {
                if pinned {
                    pinnedChannelIDs.insert(chID)
                } else {
                    pinnedChannelIDs.remove(chID)
                }
            }
            if let hidden {
                if hidden {
                    hiddenChannelIDs.insert(chID)
                } else {
                    hiddenChannelIDs.remove(chID)
                }
            }
        }
        if let newShowHidden {
            showHiddenChannels = newShowHidden
        }
        return channelPreferencesJSON()
    }

    public func channelPreferencesJSON() -> JSONValue {
        .object([
            "pinned_channel_ids": .array(pinnedChannelIDs.sorted().map(JSONValue.string)),
            "hidden_channel_ids": .array(hiddenChannelIDs.sorted().map(JSONValue.string)),
            "show_hidden_channels": .bool(showHiddenChannels)
        ])
    }

    public func socialResourceJSON() -> JSONValue {
        let relations = socialRelationsByIdentity.keys.sorted().compactMap { key in
            socialRelationsByIdentity[key]?.jsonValue()
        }
        return .object([
            "relations": .array(relations),
            "pinned_channel_ids": .array(pinnedChannelIDs.sorted().map(JSONValue.string)),
            "hidden_channel_ids": .array(hiddenChannelIDs.sorted().map(JSONValue.string)),
            "show_hidden_channels": .bool(showHiddenChannels)
        ])
    }

    public func voiceAIJSON() -> JSONValue {
        voiceAIState.jsonValue()
    }

    public func setVoiceAI(
        tier: String?,
        bvcLevel: String?,
        aecMode: String?,
        rnnoiseEnabled: Bool?,
        priorityDuckingEnabled: Bool?,
        duckFactor: Double?,
        ttsEnabled: Bool?
    ) throws -> JSONValue {
        let validTiers: Set<String> = ["off", "standard", "enhanced", "ultra"]
        let validBVC: Set<String> = ["off", "low", "medium", "high"]
        let validAEC: Set<String> = ["software_aec3", "system", "off"]
        if let tier, !validTiers.contains(tier) {
            throw MCPToolError.message("tier must be one of: off, standard, enhanced, ultra")
        }
        if let bvcLevel, !validBVC.contains(bvcLevel) {
            throw MCPToolError.message("bvc_level must be one of: off, low, medium, high")
        }
        if let aecMode, !validAEC.contains(aecMode) {
            throw MCPToolError.message("aec_mode must be one of: software_aec3, system, off")
        }
        var next = voiceAIState
        if let tier { next.tier = tier }
        if let bvcLevel { next.bvcLevel = bvcLevel }
        if let aecMode { next.aecMode = aecMode }
        if let rnnoiseEnabled { next.rnnoiseEnabled = rnnoiseEnabled }
        if let priorityDuckingEnabled { next.priorityDuckingEnabled = priorityDuckingEnabled }
        if let duckFactor {
            next.duckFactor = Self.clampDouble(duckFactor, min: 0.0, max: 1.0, fallback: next.duckFactor)
        }
        if let ttsEnabled { next.ttsEnabled = ttsEnabled }
        next.runtimeActive = (next.tier != "off" || next.rnnoiseEnabled)
        voiceAIState = next
        recordEvent(
            type: "voice_ai_updated",
            summary: next.tier,
            data: [
                "tier": .string(next.tier),
                "bvc_level": .string(next.bvcLevel),
                "aec_mode": .string(next.aecMode),
                "rnnoise_enabled": .bool(next.rnnoiseEnabled),
                "runtime_active": .bool(next.runtimeActive)
            ]
        )
        return voiceAIState.jsonValue()
    }

    public func setLoopback(mode: String, gain: Double?) throws -> JSONValue {
        guard let parsedMode = MumboLoopbackMode(rawValue: mode) else {
            throw MCPToolError.message("mode must be one of: off, local, server")
        }
        let resolvedGain = gain.map {
            Self.clampDouble($0, min: 0.0, max: 2.0, fallback: mcpLoopbackGain)
        } ?? mcpLoopbackGain
        mcpLoopbackGain = resolvedGain
        let outputMuted = boundStore?.isLoopbackOutputMuted ?? isDeafened
        let isActive = parsedMode != .off
        loopbackStatus = MumboLoopbackStatus(
            mode: parsedMode,
            isActive: isActive,
            gain: resolvedGain,
            isOutputMuted: outputMuted,
            isUplinkPaused: loopbackStatus.isUplinkPaused,
            activeSessionID: loopbackStatus.activeSessionID,
            audioLevel: loopbackStatus.audioLevel,
            audioProfile: loopbackStatus.audioProfile,
            telemetry: loopbackStatus.telemetry,
            serverDisabledReason: loopbackStatus.serverDisabledReason,
            errorMessage: loopbackStatus.errorMessage
        )
        // Security invariant: never log tokens or session secrets.
        recordEvent(
            type: "loopback_updated",
            summary: parsedMode.rawValue,
            data: [
                "mode": .string(parsedMode.rawValue),
                "gain": .double(resolvedGain),
                "is_active": .bool(isActive),
                "output_muted": .bool(outputMuted)
            ]
        )
        return loopbackV2JSON()
    }

    public func loopbackV2JSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "mode": .string(loopbackStatus.mode.rawValue),
            "gain": .double(mcpLoopbackGain),
            "is_active": .bool(loopbackStatus.mode != .off),
            "output_muted": .bool(boundStore?.isLoopbackOutputMuted ?? isDeafened)
        ]
        if let rtt = loopbackStatus.telemetry?.rttMs {
            obj["latency_ms"] = .double(rtt)
        }
        return .object(obj)
    }

    public func voiceAIResourceJSON() -> JSONValue {
        .object([
            "voice_ai": voiceAIState.jsonValue(),
            "loopback": loopbackV2JSON()
        ])
    }

    public func setLiveStage(
        layoutMode: String?,
        updateFocusedStreamID: Bool,
        focusedStreamID newFocusedStreamID: String?,
        simulateStream: [String: JSONValue]?
    ) throws -> JSONValue {
        var nextLayout = stageLayoutMode
        if let layoutMode {
            let validLayouts: Set<String> = ["hidden", "grid", "spotlight"]
            guard validLayouts.contains(layoutMode) else {
                throw MCPToolError.message("layout_mode must be one of: hidden, grid, spotlight")
            }
            nextLayout = layoutMode
        }
        var nextFocused = focusedStreamID
        if updateFocusedStreamID {
            let trimmed = newFocusedStreamID?.trimmingCharacters(in: .whitespacesAndNewlines)
            nextFocused = (trimmed?.isEmpty == false) ? trimmed : nil
        }

        var nextStreams = liveStageStreamsByID
        if let sim = simulateStream {
            guard let action = sim["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let streamID = sim["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !streamID.isEmpty
            else {
                throw MCPToolError.message("simulate_stream requires action and non-empty id")
            }
            switch action {
            case "remove":
                nextStreams.removeValue(forKey: streamID)
                if nextFocused == streamID {
                    nextFocused = nil
                }
            case "upsert":
                let existing = nextStreams[streamID]
                let source = sim["source"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? existing?.source
                    ?? "screen_share"
                guard source == "screen_share" || source == "whip" else {
                    throw MCPToolError.message("simulate_stream.source must be 'screen_share' or 'whip'")
                }
                let status = sim["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? existing?.status
                    ?? "live"
                guard status == "live" || status == "pending" || status == "ended" else {
                    throw MCPToolError.message("simulate_stream.status must be 'live', 'pending', or 'ended'")
                }
                let participantIdentity = sim["participant_identity"]?.stringValue
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 }
                    ?? existing?.participantIdentity
                    ?? currentActorIdentity()
                let title = sim["title"]?.stringValue
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 }
                    ?? existing?.title
                    ?? streamID
                // Security invariant: NEVER store or return WHIP stream keys or ingest URLs.
                nextStreams[streamID] = MCPLiveStageStream(
                    id: streamID,
                    participantIdentity: participantIdentity,
                    source: source,
                    title: title,
                    status: status
                )
            default:
                throw MCPToolError.message("simulate_stream.action must be 'upsert' or 'remove'")
            }
        }

        stageLayoutMode = nextLayout
        focusedStreamID = nextFocused
        liveStageStreamsByID = nextStreams
        recordEvent(
            type: "live_stage_updated",
            summary: stageLayoutMode,
            data: [
                "layout_mode": .string(stageLayoutMode),
                "stream_count": .int(liveStageStreamsByID.count)
            ]
        )
        return liveStageJSON()
    }

    public func liveStageJSON() -> JSONValue {
        let streams = liveStageStreamsByID.keys.sorted().compactMap { key in
            liveStageStreamsByID[key]?.jsonValue()
        }
        var obj: [String: JSONValue] = [
            "layout_mode": .string(stageLayoutMode),
            "streams": .array(streams),
            "stream_count": .int(streams.count)
        ]
        if let focusedStreamID {
            obj["focused_stream_id"] = .string(focusedStreamID)
        }
        return .object(obj)
    }

    public func unreadSummaryJSON() -> JSONValue {
        let channelKeys = Set(channelUnreadCounts.keys).union(channelUnreadMentionCounts.keys).sorted()
        var channelUnreadsObj: [String: JSONValue] = [:]
        for chID in channelKeys {
            let unread = channelUnreadCounts[chID] ?? 0
            let mention = channelUnreadMentionCounts[chID] ?? 0
            if unread > 0 || mention > 0 {
                channelUnreadsObj[chID] = .object([
                    "unread_count": .int(unread),
                    "unread_mention_count": .int(mention)
                ])
            }
        }
        var dmUnreadsObj: [String: JSONValue] = [:]
        for peer in directUnreadCounts.keys.sorted() {
            let count = directUnreadCounts[peer] ?? 0
            if count > 0 {
                dmUnreadsObj[peer] = .int(count)
            }
        }
        var obj: [String: JSONValue] = [
            "total_unread_count": .int(totalUnreadCount),
            "total_unread_mention_count": .int(totalUnreadMentionCount),
            "channel_unreads": .object(channelUnreadsObj),
            "dm_unreads": .object(dmUnreadsObj)
        ]
        if let pendingNotificationDestinationJSON {
            obj["pending_notification_destination"] = pendingNotificationDestinationJSON
        }
        return .object(obj)
    }

    private func syncChannelChatLegacyMirror(updatedRecord: MCPMessageRecord, dict: [String: JSONValue]) {
        if let mirrorIdx = chatMessages.firstIndex(where: { existing in
            if let existingID = existing["id"]?.stringValue {
                return updatedRecord.matchesID(existingID)
            }
            if let existingInt = existing["id"]?.intValue {
                return updatedRecord.matchesID(String(existingInt))
            }
            return false
        }) {
            chatMessages[mirrorIdx] = dict
        }
    }

    private static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    private static func clampDouble(_ value: Double, min lower: Double, max upper: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.max(lower, Swift.min(upper, value))
    }

    private static func advanceReadCursor(
        current: String?,
        requested: String,
        messages: [MCPMessageRecord]
    ) -> String {
        guard let current, !current.isEmpty else { return requested }
        let currentIdx = messages.firstIndex(where: { $0.matchesID(current) })
        let requestedIdx = messages.firstIndex(where: { $0.matchesID(requested) })
        if let cIdx = currentIdx, let rIdx = requestedIdx {
            return rIdx >= cIdx ? requested : current
        }
        if requestedIdx != nil {
            return requested
        }
        if currentIdx != nil {
            return current
        }
        if let cNum = extractTrailingUInt64(current), let rNum = extractTrailingUInt64(requested) {
            return rNum >= cNum ? requested : current
        }
        return requested
    }

    private static func extractTrailingUInt64(_ raw: String) -> UInt64? {
        if let direct = UInt64(raw) { return direct }
        let digits = raw.reversed().prefix(while: { $0.isNumber }).reversed()
        return digits.isEmpty ? nil : UInt64(String(digits))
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
            "dm_count": .int(totalDMCount),
            "total_unread_count": .int(totalUnreadCount),
            "total_unread_mention_count": .int(totalUnreadMentionCount),
            "loopback_mode": .string(loopbackStatus.mode.rawValue),
            "stage_layout_mode": .string(stageLayoutMode),
            "voice_ai_tier": .string(voiceAIState.tier),
            "bookmark_count": .int(bookmarks.count),
            "event_count": .int(eventLog.count)
        ])
    }
}

public enum MCPToolError: Error, LocalizedError, Equatable, Sendable {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case let .message(msg):
            return msg
        }
    }
}

public struct MCPReactionSummary: Equatable, Sendable {
    public let emoji: String
    public let count: Int
    public let reactedByMe: Bool

    public func jsonValue() -> JSONValue {
        .object([
            "emoji": .string(emoji),
            "count": .int(count),
            "reacted_by_me": .bool(reactedByMe)
        ])
    }
}

private struct MCPMessageRecord: Equatable, Sendable {
    let id: String
    let numericID: Int?
    let scope: String
    let channelID: String?
    let peerIdentity: String?
    let sender: String
    var text: String
    let transportMode: String?
    let replyToID: String?
    var attachmentIDs: [String]
    let mentionAll: Bool
    let mentionIdentities: [String]
    let mentionedMe: Bool
    var reactionsByEmoji: [String: Set<String>]
    var syncedReactions: [MCPReactionSummary]?
    var editedAtMs: Int64?
    var deleted: Bool
    var deletedAtMs: Int64?
    let timestampMs: Int64
    let timestampISO8601: String

    func matchesID(_ candidate: String) -> Bool {
        if id == candidate { return true }
        if let numericID, String(numericID) == candidate { return true }
        return false
    }

    mutating func applyTombstone(deletedAtMs nowMs: Int64) {
        if !deleted {
            deleted = true
            deletedAtMs = nowMs
        }
        text = ""
        attachmentIDs = []
    }

    mutating func updateReaction(emoji: String, actor: String, add: Bool, currentIdentity: String) {
        if let existing = syncedReactions {
            // Materialize synced summaries before applying local actor toggle.
            var materialized: [String: Set<String>] = [:]
            for item in existing {
                var actors = Set<String>()
                var remaining = item.count
                if item.reactedByMe {
                    actors.insert(currentIdentity)
                    remaining -= 1
                }
                var i = 0
                while remaining > 0 {
                    let placeholder = "__peer_\(i)"
                    i += 1
                    if placeholder != currentIdentity && placeholder != actor {
                        actors.insert(placeholder)
                        remaining -= 1
                    }
                }
                if !actors.isEmpty {
                    materialized[item.emoji] = actors
                }
            }
            reactionsByEmoji = materialized
            syncedReactions = nil
        }

        var actors = reactionsByEmoji[emoji] ?? []
        if add {
            actors.insert(actor)
        } else {
            actors.remove(actor)
        }
        if actors.isEmpty {
            reactionsByEmoji.removeValue(forKey: emoji)
        } else {
            reactionsByEmoji[emoji] = actors
        }
    }

    func reactionsJSON(currentIdentity: String) -> JSONValue {
        if let syncedReactions {
            let sorted = syncedReactions.sorted { $0.emoji < $1.emoji }
            return .array(sorted.map { $0.jsonValue() })
        }
        let sortedEmojis = reactionsByEmoji.keys.sorted()
        let items: [JSONValue] = sortedEmojis.compactMap { emoji in
            guard let actors = reactionsByEmoji[emoji], !actors.isEmpty else { return nil }
            return MCPReactionSummary(
                emoji: emoji,
                count: actors.count,
                reactedByMe: actors.contains(currentIdentity)
            ).jsonValue()
        }
        return .array(items)
    }

    func toJSONDictionary(currentIdentity: String) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "id": numericID.map(JSONValue.int) ?? .string(id),
            "scope": .string(scope),
            "sender": .string(sender),
            "text": .string(text),
            "attachment_ids": .array(attachmentIDs.map(JSONValue.string)),
            "reactions": reactionsJSON(currentIdentity: currentIdentity),
            "deleted": .bool(deleted),
            "timestamp_ms": .int(Int(clamping: timestampMs))
        ]
        if let channelID {
            obj["channel_id"] = .string(channelID)
        }
        if let peerIdentity {
            obj["peer_identity"] = .string(peerIdentity)
        }
        if let transportMode {
            obj["transport_mode"] = .string(transportMode)
        }
        if scope == "channel" {
            obj["timestamp"] = .string(timestampISO8601)
        }
        if let replyToID {
            obj["reply_to_id"] = .string(replyToID)
        }
        if let editedAtMs {
            obj["edited_at_ms"] = .int(Int(clamping: editedAtMs))
        }
        if let deletedAtMs {
            obj["deleted_at_ms"] = .int(Int(clamping: deletedAtMs))
        }
        return obj
    }
}

public struct MCPSocialRelation: Equatable, Sendable {
    public let identity: String
    public var isFriend: Bool
    public var isIgnored: Bool
    public var alias: String?
    public var note: String?

    public init(
        identity: String,
        isFriend: Bool = false,
        isIgnored: Bool = false,
        alias: String? = nil,
        note: String? = nil
    ) {
        self.identity = identity
        self.isFriend = isFriend
        self.isIgnored = isIgnored
        self.alias = alias
        self.note = note
    }

    public func jsonValue() -> JSONValue {
        var obj: [String: JSONValue] = [
            "identity": .string(identity),
            "is_friend": .bool(isFriend),
            "is_ignored": .bool(isIgnored)
        ]
        if let alias {
            obj["alias"] = .string(alias)
        }
        if let note {
            obj["note"] = .string(note)
        }
        return .object(obj)
    }
}

public struct MCPVoiceAIState: Equatable, Sendable {
    public var tier: String
    public var bvcLevel: String
    public var aecMode: String
    public var rnnoiseEnabled: Bool
    public var priorityDuckingEnabled: Bool
    public var duckFactor: Double
    public var ttsEnabled: Bool
    public var runtimeActive: Bool
    public var fallbackReason: String?

    public init(
        tier: String = "off",
        bvcLevel: String = "off",
        aecMode: String = "software_aec3",
        rnnoiseEnabled: Bool = false,
        priorityDuckingEnabled: Bool = false,
        duckFactor: Double = 0.35,
        ttsEnabled: Bool = false,
        runtimeActive: Bool = false,
        fallbackReason: String? = nil
    ) {
        self.tier = tier
        self.bvcLevel = bvcLevel
        self.aecMode = aecMode
        self.rnnoiseEnabled = rnnoiseEnabled
        self.priorityDuckingEnabled = priorityDuckingEnabled
        self.duckFactor = duckFactor
        self.ttsEnabled = ttsEnabled
        self.runtimeActive = runtimeActive
        self.fallbackReason = fallbackReason
    }

    public func jsonValue() -> JSONValue {
        .object([
            "tier": .string(tier),
            "bvc_level": .string(bvcLevel),
            "aec_mode": .string(aecMode),
            "rnnoise_enabled": .bool(rnnoiseEnabled),
            "priority_ducking_enabled": .bool(priorityDuckingEnabled),
            "duck_factor": .double(duckFactor),
            "tts_enabled": .bool(ttsEnabled),
            "runtime_active": .bool(runtimeActive),
            "fallback_reason": fallbackReason.map(JSONValue.string) ?? .null
        ])
    }
}

public struct MCPLiveStageStream: Equatable, Sendable {
    public let id: String
    public let participantIdentity: String
    public let source: String
    public let title: String
    public let status: String

    public func jsonValue() -> JSONValue {
        .object([
            "id": .string(id),
            "participant_identity": .string(participantIdentity),
            "source": .string(source),
            "title": .string(title),
            "status": .string(status)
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
