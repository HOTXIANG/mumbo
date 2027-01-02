import Combine
import Foundation

// MARK: - Notification Navigation Destination

/// Target conversation activated when the user clicks/taps a system notification.
public enum MumboNotificationDestination: Equatable, Sendable {
    case channel(channelID: String)
    case directMessage(peerIdentity: String, displayName: String)
}

// MARK: - Priority Speaker Ducking Engine (Pure Logic, Injectable Clock)

/// Configuration for client-side Priority Speaker ducking.
public struct PrioritySpeakerDuckingConfig: Equatable, Sendable {
    public static let defaultDuckFactor: Double = 0.25
    public static let defaultAttackDuration: TimeInterval = 0.040
    public static let defaultReleaseDuration: TimeInterval = 0.350
    public static let `default` = PrioritySpeakerDuckingConfig()

    public var isEnabled: Bool
    /// Gain multiplier applied to non-priority remote participants when ducking is fully engaged (`0.0...1.0`).
    /// Defaults to `0.25` (approximately `-12 dB`).
    public var duckFactor: Double
    /// Attack ramp duration in seconds (default `0.040` / `40 ms`).
    public var attackDuration: TimeInterval
    /// Release ramp duration in seconds (default `0.350` / `350 ms`).
    public var releaseDuration: TimeInterval

    public init(
        isEnabled: Bool = true,
        duckFactor: Double = defaultDuckFactor,
        attackDuration: TimeInterval = defaultAttackDuration,
        releaseDuration: TimeInterval = defaultReleaseDuration
    ) {
        self.isEnabled = isEnabled
        self.duckFactor = duckFactor.isNaN ? Self.defaultDuckFactor : min(1.0, max(0.0, duckFactor))
        self.attackDuration = (attackDuration.isNaN || attackDuration < 0) ? 0.0 : attackDuration
        self.releaseDuration = (releaseDuration.isNaN || releaseDuration < 0) ? 0.0 : releaseDuration
    }
}

/// Snapshot of a participant evaluated by `PrioritySpeakerDuckingController`.
public struct PrioritySpeakerDuckingParticipant: Equatable, Sendable {
    public let id: String
    public let isPrioritySpeaker: Bool
    public let isSpeaking: Bool
    public let isLocallyMuted: Bool
    public let isRemoteMuted: Bool
    public let isSelf: Bool
    public let localVolume: Double

    public init(
        id: String,
        isPrioritySpeaker: Bool,
        isSpeaking: Bool,
        isLocallyMuted: Bool,
        isRemoteMuted: Bool = false,
        isSelf: Bool,
        localVolume: Double = 1.0
    ) {
        self.id = id
        self.isPrioritySpeaker = isPrioritySpeaker
        self.isSpeaking = isSpeaking
        self.isLocallyMuted = isLocallyMuted
        self.isRemoteMuted = isRemoteMuted
        self.isSelf = isSelf
        self.localVolume = ParticipantAudioPreference.clampVolume(localVolume)
    }
}

/// Pure, deterministic state machine computing Attack/Release ducking envelopes
/// using an injectable monotonic timestamp (`now: TimeInterval` in seconds).
public struct PrioritySpeakerDuckingController: Equatable, Sendable {
    public var config: PrioritySpeakerDuckingConfig {
        didSet {
            if !config.isEnabled {
                duckAmount = 0.0
                targetDuckAmount = 0.0
            }
        }
    }

    /// Normalized envelope level in `0.0...1.0` (`0.0` = unducked, `1.0` = fully ducked).
    public private(set) var duckAmount: Double = 0.0
    /// Target envelope level determined on the latest `step(...)` call.
    public private(set) var targetDuckAmount: Double = 0.0
    private var lastTimestamp: TimeInterval?

    public init(config: PrioritySpeakerDuckingConfig = .default) {
        self.config = config
    }

    /// Returns `true` when ducking is currently engaged or targeted active.
    public var isDuckingActive: Bool {
        config.isEnabled && (targetDuckAmount > 0.0 || duckAmount > 0.0)
    }

    /// Returns `true` when the envelope has reached its target level and needs no further ticking.
    public var isSettled: Bool {
        abs(duckAmount - targetDuckAmount) <= 0.000_001
    }

    /// Current gain multiplier applied to non-priority remote participants (`duckFactor...1.0`).
    public var currentDuckMultiplier: Double {
        guard config.isEnabled else { return 1.0 }
        return 1.0 - duckAmount * (1.0 - config.duckFactor)
    }

    /// Advances the ducking envelope using the provided monotonic timestamp `now` (in seconds).
    /// Returns the updated `currentDuckMultiplier`.
    @discardableResult
    public mutating func step(
        participants: [PrioritySpeakerDuckingParticipant],
        isLocalDeafened: Bool = false,
        now: TimeInterval
    ) -> Double {
        let shouldDuck = config.isEnabled
            && !isLocalDeafened
            && participants.contains { participant in
                !participant.isSelf
                    && participant.isPrioritySpeaker
                    && participant.isSpeaking
                    && !participant.isLocallyMuted
                    && !participant.isRemoteMuted
            }

        guard config.isEnabled else {
            targetDuckAmount = 0.0
            duckAmount = 0.0
            lastTimestamp = now
            return 1.0
        }

        targetDuckAmount = shouldDuck ? 1.0 : 0.0

        guard let previous = lastTimestamp else {
            lastTimestamp = now
            if shouldDuck, config.attackDuration == 0.0 {
                duckAmount = 1.0
            } else if !shouldDuck, config.releaseDuration == 0.0 {
                duckAmount = 0.0
            }
            return currentDuckMultiplier
        }

        let dt = max(0.0, now - previous)
        lastTimestamp = now

        if shouldDuck {
            if config.attackDuration <= 0.0 {
                duckAmount = 1.0
            } else {
                duckAmount = min(1.0, duckAmount + dt / config.attackDuration)
            }
        } else {
            if config.releaseDuration <= 0.0 {
                duckAmount = 0.0
            } else {
                duckAmount = max(0.0, duckAmount - dt / config.releaseDuration)
            }
        }

        if isSettled {
            duckAmount = targetDuckAmount
        }
        return currentDuckMultiplier
    }

    /// Computes effective playout gain (`0.0...3.0`) for a single participant.
    /// Self is never ducked; priority speakers never duck one another; locally muted
    /// participants and deafened local state always resolve to `0.0`.
    public func effectiveVolume(
        for participant: PrioritySpeakerDuckingParticipant,
        isLocalDeafened: Bool = false
    ) -> Double {
        if participant.isSelf {
            return 1.0
        }
        if isLocalDeafened || participant.isLocallyMuted {
            return 0.0
        }
        let baseVolume = ParticipantAudioPreference.clampVolume(participant.localVolume)
        guard config.isEnabled, !participant.isPrioritySpeaker else {
            return baseVolume
        }
        return baseVolume * currentDuckMultiplier
    }

    /// Computes effective playout gains for all non-self participants in the channel.
    public func effectiveVolumes(
        for participants: [PrioritySpeakerDuckingParticipant],
        isLocalDeafened: Bool = false
    ) -> [String: Double] {
        var volumes: [String: Double] = [:]
        volumes.reserveCapacity(participants.count)
        for participant in participants where !participant.isSelf {
            volumes[participant.id] = effectiveVolume(for: participant, isLocalDeafened: isLocalDeafened)
        }
        return volumes
    }

    /// Clears envelope state back to idle unducked gain (`1.0`).
    public mutating func reset() {
        duckAmount = 0.0
        targetDuckAmount = 0.0
        lastTimestamp = nil
    }
}

@MainActor
public final class MumboSessionStore: ObservableObject {
    nonisolated public static let defaultBookmarksStorageKey = "mumbo.server.bookmarks.v1"
    nonisolated public static let defaultRecentServersStorageKey = "mumbo.server.recents.v1"
    nonisolated private static let maxRecentServers = 10

    // MARK: - Published State

    @Published public var bookmarks: [MumboServerBookmark]
    @Published public private(set) var recentServers: [MumboRecentServer]
    @Published public private(set) var activeBookmark: MumboServerBookmark?
    @Published public private(set) var serverInfo: MumboServerInfo?
    @Published public private(set) var channels: [MumboChannel] = []
    @Published public private(set) var serverParticipants: [PresenceParticipant] = []
    @Published public private(set) var activeChannelID: String?
    @Published public private(set) var connectionState: VoiceConnectionState = .disconnected
    @Published public private(set) var controlPlaneState: ControlPlaneState = .disconnected
    @Published public private(set) var mediaPlaneState: MediaPlaneState = .disconnected
    // MARK: - Leaf-Only High-Frequency Sub-Stores (#637)

    /// Isolates ~30 Hz audio level, loopback metering, and speaking-state updates so
    /// scroll containers (`NavigationSplitView`, `MessagesView`, `ChannelTreeView`, sheets)
    /// are never invalidated on metering ticks.
    public let audioTelemetry = MumboAudioTelemetryStore()
    /// Isolates ping tracking and active server RTT latency updates from root invalidations.
    public let latencyStore = MumboLatencyStore()
    /// Isolates channel switch transition milestones from root invalidations.
    public let channelSwitchStore = MumboChannelSwitchStore()

    @Published public private(set) var liveParticipants: [MumboParticipant] = []
    public var localAudioLevel: Float { audioTelemetry.localAudioLevel }
    public var localInputMonitorLevel: Float { audioTelemetry.localInputMonitorLevel }
    @Published public private(set) var isLocalInputCaptureActive: Bool = false
    public var localInputMonitorDBFS: Float {
        audioTelemetry.localInputMonitorDBFS
    }
    @Published public private(set) var inputDevices: [MumboAudioDevice] = []
    @Published public private(set) var outputDevices: [MumboAudioDevice] = []
    @Published public private(set) var selectedInputDeviceID: String?
    @Published public private(set) var selectedOutputDeviceID: String?
    @Published public private(set) var audioProcessingBackendStatus: AudioProcessingBackendStatus?
    @Published public private(set) var participantVolumes: [String: Double] = [:]
    @Published public private(set) var locallyMutedParticipantIDs: Set<String> = []
    @Published public private(set) var manualSplitParticipantIDs: Set<String> = []
    @Published public private(set) var enabledRemotePluginIdentities: Set<String> = []
    @Published public private(set) var downlinkAudioStatus: MumboAudioMixStatus = .defaultDirect
    public let audioMixCoordinator: MumboAudioMixCoordinator
    private var audioMixTransportDriver: VoiceTransportAudioMixDriver?
    private weak var remotePluginObserver: (any MumboRemotePluginObserver)?
    private var knownRemoteParticipantIDsForMix: Set<String> = []
    private var isSyncingDownlinkModeFromPreferences: Bool = false
    @Published public private(set) var participantSocialPreferences: [String: ParticipantSocialPreference] = [:]
    @Published public private(set) var pinnedChannelIDs: Set<String> = []
    @Published public private(set) var hiddenChannelIDs: Set<String> = []
    @Published public private(set) var showHiddenChannels: Bool = false
    @Published public private(set) var pendingPasswordPrompt: PendingChannelPasswordPrompt?
    @Published public private(set) var pendingMovePasswordPrompt: PendingChannelMovePasswordPrompt?
    @Published public private(set) var chatMessagesByChannel: [String: [MumboChatMessage]] = [:]
    @Published public private(set) var chatHistoryCursorByChannel: [String: String] = [:]
    @Published public private(set) var chatHistoryHasMoreByChannel: [String: Bool] = [:]
    @Published public private(set) var isLoadingChatHistoryByChannel: Set<String> = []
    @Published public private(set) var directMessagesByPeer: [String: [MumboChatMessage]] = [:]
    @Published public private(set) var directConversations: [MumboDirectConversation] = []
    @Published public private(set) var directHistoryCursorByPeer: [String: String] = [:]
    @Published public private(set) var directHistoryHasMoreByPeer: [String: Bool] = [:]
    @Published public private(set) var unreadCountsByChannel: [String: Int] = [:]
    @Published public private(set) var unreadMentionCountsByChannel: [String: Int] = [:]
    @Published public private(set) var directUnreadCountsByPeer: [String: Int] = [:]
    /// Optional hook invoked when an incoming channel message mentions the local user or `@all`,
    /// gated by `preferences.notificationsEnabled && preferences.notificationPreferences.chatMention`,
    /// active-window focus, self-suppression, replay suppression, and `ignoredParticipantIDs`.
    public var onMentionNotification: ((MumboChatMessage, String) -> Void)?
    /// Optional hook invoked when an incoming 1:1 direct message arrives while unfocused,
    /// gated by `preferences.notificationsEnabled && preferences.notificationPreferences.directMessage`,
    /// active-window focus, self-suppression, replay suppression, and `ignoredParticipantIDs`.
    public var onDirectMessageNotification: ((MumboChatMessage, String) -> Void)?
    /// Optional hook invoked when a channel conversation is marked read (focused in an active window).
    public var onChannelConversationRead: ((String) -> Void)?
    /// Optional hook invoked when a direct-message conversation is marked read (focused in an active window).
    public var onDirectConversationRead: ((String) -> Void)?
    /// Pending conversation destination requested by clicking/activating a system notification.
    @Published public private(set) var pendingNotificationDestination: MumboNotificationDestination?
    /// Tracks whether the app's main conversation window is currently active/visible in the foreground.
    @Published public private(set) var isApplicationActive: Bool = true
    /// Tracks whether the conversation timeline surface is currently visible (separate from app foreground state
    /// so compact iOS tabs can suppress hidden-tab unread auto-clearing without pausing latency polling).
    @Published public private(set) var isConversationSurfaceVisible: Bool = true
    /// Tracks whether the currently focused conversation timeline is pinned to the bottom.
    @Published public private(set) var isFocusedConversationPinnedToBottom: Bool = true
    @Published public private(set) var channelReadCursorsByChannel: [String: [MumboReadCursor]] = [:]
    @Published public private(set) var directReadCursorsByPeer: [String: MumboDirectReadCursor] = [:]
    @Published public private(set) var directPeerReceiptsByPeer: [String: MumboPeerReadReceipt] = [:]
    @Published public private(set) var typingParticipantsByChannel: [String: [TypingParticipant]] = [:]
    @Published public private(set) var directTypingParticipantsByPeer: [String: [TypingParticipant]] = [:]
    @Published public private(set) var ignoredParticipantIDs: Set<String> = []
    @Published public private(set) var focusedChannelID: String?
    @Published public private(set) var focusedDirectPeerID: String?
    @Published public private(set) var attachmentsByID: [String: MumboAttachment] = [:]
    @Published public private(set) var userProfilesByID: [String: MumboUserProfile] = [:]
    @Published public private(set) var avatarVersionsByID: [String: String] = [:]
    @Published public private(set) var sessionScopeGeneration: UInt64 = 0
    @Published public private(set) var textStreamEventsByChannel: [String: [MumboTextMessage]] = [:]
    @Published public private(set) var byteStreamsByChannel: [String: [MumboByteStreamMessage]] = [:]
    @Published public private(set) var byteTransferProgress: [MumboByteTransferProgress] = []
    @Published public private(set) var seenMessageIDsByChannel: [String: Set<String>] = [:]
    public let attachmentCache = MumboAttachmentCache()
    public let avatarCache: MumboAvatarCache
    private var seenClientMsgKeysByChannel: [String: Set<String>] = [:]
    private var seenClientMsgKeysByPeer: [String: Set<String>] = [:]
    private var directConversationsMutationGeneration: UInt64 = 0
    private var seenTextStreamKeysByChannel: [String: Set<String>] = [:]
    private var unreadTracker = MumboUnreadTracker()
    private var lastReportedChannelCursorByChannel: [String: (id: String, seq: UInt64?)] = [:]
    private var lastReportedDirectCursorByPeer: [String: (id: String, seq: UInt64?)] = [:]
    private var channelReadReportTasks: [String: Task<Void, Never>] = [:]
    private var channelReadReportTaskIDs: [String: UUID] = [:]
    private var directReadReportTasks: [String: Task<Void, Never>] = [:]
    private var directReadReportTaskIDs: [String: UUID] = [:]
    private enum TypingBucketKey: Hashable {
        case channel(channelID: String, identity: String)
        case direct(peerIdentity: String, identity: String)
    }

    private enum OutboundTypingTarget: Equatable {
        case channel(String)
        case direct(String)
    }

    private var typingExpiryTasks: [TypingBucketKey: Task<Void, Never>] = [:]
    private var typingExpiryTaskIDs: [TypingBucketKey: UUID] = [:]
    private var activeOutboundTypingTarget: OutboundTypingTarget?
    private var outboundTypingHeartbeatTask: Task<Void, Never>?
    private var outboundTypingIdleTask: Task<Void, Never>?
    private var outboundTypingTaskGeneration: UInt64 = 0
    private let typingHeartbeatInterval: Duration
    private let typingIdleTimeout: Duration
    private let typingClock: @Sendable () -> Date
    private var activeEventStreamToken: String?
    private var eventSequenceApplied: UInt64 = 0
    private let readCursorDebounceDuration: Duration
    private var hasLoadedInitialPresence: Bool = false
    /// In-memory only join JWT for authenticated messaging & attachment endpoints.
    /// Never persisted to disk, logged, or exposed in descriptions.
    private var activeJoinToken: String?
    /// Server-confirmed identity bound to `activeJoinToken` (populated from `JoinTokenResponse.identity`).
    @Published public private(set) var activeJoinTokenIdentity: String?
    /// Set to `true` when sending a DM fails with HTTP `403 account_required`.
    /// Cleared upon signing in or disconnecting; never stores peer IDs or message contents.
    @Published public private(set) var directMessageRequiresAccount: Bool = false
    private var mediaOperationGeneration: UInt64 = 0
    @Published public private(set) var e2eeStatus: MumboE2EEStatus = .disabled
    @Published public private(set) var channelMediaACL: ChannelMediaACL = .audioOnly
    @Published public private(set) var isScreenShareEnabled: Bool = false
    @Published public private(set) var isCameraEnabled: Bool = false
    @Published public private(set) var screenShareCaptureBackend: ScreenShareCaptureBackend?
    @Published public private(set) var remoteVideoTracks: [RemoteVideoTrackInfo] = []
    @Published public private(set) var mediaError: String?
    // MARK: Distributed Media Nodes & Split Live-Stream State (#771)
    @Published public private(set) var splitStreamState: SplitStreamRoomState = .disconnected
    @Published public private(set) var splitStreamError: String?
    @Published public private(set) var isActiveChannelStreamSplit: Bool = false
    @Published public private(set) var activeStreamNodeID: String?
    @Published public private(set) var activeStreamNodeRegion: String?
    @Published public private(set) var activeLiveRoomName: String?
    private var activeVoiceNodeURL: String?
    private var activeLiveTokenRole: LiveStreamTokenRole?
    private var activeSplitStreamGeneration: UInt64 = 0
    private var activeSplitStreamTask: Task<Void, Never>?
    // MARK: LiveStage & WHIP State (#486)
    @Published public private(set) var liveStreamsByChannel: [String: [LiveStream]] = [:]
    @Published public private(set) var channelLiveMetaByChannel: [String: ChannelLiveMeta] = [:]
    @Published public private(set) var activeWatchedTrackIDs: Set<String> = []
    @Published public private(set) var focusedStageTrackID: String?
    @Published public private(set) var streamAudioVolumes: [String: Double] = [:]
    @Published public private(set) var streamAudioMutedIDs: Set<String> = []
    @Published public var stageLayoutMode: LiveStageLayoutMode = .hidden
    @Published public var isGoLiveSheetPresented: Bool = false
    /// Volatile in-memory WHIP session holding the one-time `stream_key`.
    /// Never persisted, logged, toasted, or exposed via MCP.
    @Published public private(set) var activeWhipSession: ActiveWhipSession?
    @Published public private(set) var whipError: String?
    @Published public private(set) var isWhipOperationInFlight: Bool = false
    @Published public private(set) var whipPasswordRequiredChannelID: String?
    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var loopbackMode: MumboLoopbackMode = .off
    @Published public var loopbackGain: Double = MumboLoopbackDefaults.defaultGain {
        didSet {
            let clamped = MumboLoopbackDefaults.clampGain(loopbackGain)
            if clamped != loopbackGain {
                loopbackGain = clamped
                return
            }
            voiceTransport.setLoopbackGain(clamped)
        }
    }
    @Published public private(set) var isLoopbackActive: Bool = false
    @Published public private(set) var isLoopbackStarting: Bool = false
    @Published public private(set) var activeLoopbackSessionID: String?
    public var loopbackAudioLevel: Float { audioTelemetry.loopbackAudioLevel }
    @Published public private(set) var loopbackAudioProfile: ChannelAudioProfile?
    public var loopbackTelemetry: MumboLoopbackTelemetry? { audioTelemetry.loopbackTelemetry }
    @Published public private(set) var loopbackError: String?
    @Published public private(set) var isChannelUplinkPausedForLoopback: Bool = false
    public var pingTracker: MumboServerPingTracker { latencyStore.pingTracker }
    @Published public var pendingServerSwitch: MumboPendingDeepLinkSwitch?
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var isDeafened: Bool = false
    @Published public private(set) var isServerMuted: Bool = false
    @Published public private(set) var isServerDeafened: Bool = false
    @Published public var transmitMode: MumboTransmitMode = .vad {
        didSet {
            voiceTransport.setTransmitMode(transmitMode)
            if !isSyncingTransmitModeFromPreferences && preferences.transmitMode != transmitMode {
                preferences.transmitMode = transmitMode
            }
            if transmitMode == .ptt && oldValue != .ptt {
                isMuted = true
                audioTelemetry.updateLocalAudioLevel(0.0)
            }
        }
    }
    @Published public var showPTTButton: Bool = false {
        didSet {
            if !isSyncingShowPTTButtonFromPreferences && preferences.showPTTButton != showPTTButton {
                preferences.showPTTButton = showPTTButton
            }
        }
    }
    @Published public var channelFilterText: String = ""
    @Published public var toast: MumboToast?
    @Published public private(set) var isLoading: Bool = false
    public var channelSwitchTransition: ChannelSwitchTransition { channelSwitchStore.transition }
    public var serverLatencyMs: Int? { latencyStore.serverLatencyMs }
    private var channelSwitchGeneration: UInt64 = 0
    private var activeSwitchTask: Task<Bool, Never>?
    private var activeSwitchProgressTask: Task<Void, Never>?
    private var activeBackgroundRefreshTask: Task<Void, Never>?
    @Published public private(set) var resolvedIdentity: MumboResolvedIdentitySummary?
    @Published public private(set) var isCredentialStoreLocked: Bool = false
    @Published public private(set) var isNetworkAvailable: Bool = true
    @Published public private(set) var lastClientError: MumboClientError?
    @Published public private(set) var savedIntentMuted: Bool = false
    @Published public private(set) var savedIntentDeafened: Bool = false

    public var hasStoredAuthSession: Bool {
        resolvedIdentity?.hasStoredCredentials ?? false
    }

    /// The stored auth session scoped strictly to the currently connected canonical server URL.
    private var activeServerScopedAuthSession: MumboStoredAuthSession? {
        guard let session = activeAuthSession,
              let activeBookmark,
              let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
              session.canonicalServerURL == canonical else {
            return nil
        }
        return session
    }

    /// `true` when the active server has a non-guest server-issued account session.
    public var isSignedInToServerAccount: Bool {
        if let session = activeServerScopedAuthSession {
            return !session.isGuest
        }
        guard let resolved = resolvedIdentity,
              let activeBookmark,
              let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
              resolved.canonicalServerURL == canonical else {
            return false
        }
        return !resolved.isGuest
    }

    /// Authoritative local identity for outbound sends, edits/deletes, reactions, typing,
    /// read cursors, mention self-filtering, and `isFromSelf`:
    /// 1. Server-confirmed `activeJoinTokenIdentity` (bound to `activeJoinToken`)
    /// 2. Signed-in `activeAuthSession?.user.userID` (or non-guest `resolvedIdentity?.userID`) scoped to active server
    /// 3. Guest fallback `activeBookmark?.identity`
    public var effectiveLocalIdentity: String? {
        if activeJoinToken != nil,
           let tokenIdentity = activeJoinTokenIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tokenIdentity.isEmpty {
            return tokenIdentity
        }
        if let session = activeServerScopedAuthSession {
            let userID = session.user.userID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !userID.isEmpty {
                return userID
            }
        }
        if let resolved = resolvedIdentity,
           !resolved.isGuest,
           let activeBookmark,
           let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
           resolved.canonicalServerURL == canonical {
            let userID = resolved.userID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !userID.isEmpty {
                return userID
            }
        }
        if let guestIdentity = activeBookmark?.identity.trimmingCharacters(in: .whitespacesAndNewlines),
           !guestIdentity.isEmpty {
            return guestIdentity
        }
        return nil
    }

    /// Authoritative display name matching `effectiveLocalIdentity`, never leaking raw `usr_...`
    /// when a display name or username is available.
    public var effectiveLocalDisplayName: String? {
        if let session = activeServerScopedAuthSession, !session.isGuest {
            return MumboResolvedIdentitySummary.resolveDisplayLabel(
                displayName: session.user.displayName,
                username: session.user.username,
                userID: session.user.userID,
                isGuest: false
            )
        }
        if let resolved = resolvedIdentity,
           !resolved.isGuest,
           let activeBookmark,
           let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
           resolved.canonicalServerURL == canonical {
            return resolved.preferredDisplayLabel
        }
        if let bookmark = activeBookmark {
            return MumboResolvedIdentitySummary.resolveDisplayLabel(
                displayName: bookmark.displayName,
                username: bookmark.savedUsername,
                userID: bookmark.identity,
                isGuest: bookmark.authMode == .guest
            )
        }
        return effectiveLocalIdentity
    }

    /// Canonical server URLs known to have a remembered `.accountPassword` entry in secure storage.
    /// Contains only non-secret URL scope keys — never password bytes.
    @Published public private(set) var rememberedPasswordServerURLs: Set<String> = []
    /// Non-secret owner username metadata (`canonicalServerURL -> normalizedUsername`) binding
    /// each single-slot `.accountPassword` entry strictly to the account that saved it.
    private var accountPasswordOwners: [String: String] = [:]

    private var accountPasswordOwnersStorageKey: String {
        "\(bookmarksStorageKey).accountPasswordOwners"
    }

    private func persistAccountPasswordOwners() {
        userDefaults.set(accountPasswordOwners, forKey: accountPasswordOwnersStorageKey)
    }

    private func rememberedPasswordOwnerUsername(for canonicalURL: String) -> String? {
        guard let owner = accountPasswordOwners[canonicalURL].map(MumboAccountAuthValidation.normalizedUsername),
              !owner.isEmpty else {
            return nil
        }
        return owner
    }

    /// Returns `true` if a remembered account password exists in secure storage for `serverURL`.
    public func hasRememberedPassword(forServerURL serverURL: String?) -> Bool {
        guard let serverURL,
              let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: serverURL) else {
            return false
        }
        return rememberedPasswordServerURLs.contains(canonical)
    }

    /// Returns `true` if the active server (or currently hydrated identity server) has a remembered password in Keychain.
    public var hasRememberedPasswordForActiveServer: Bool {
        hasRememberedPassword(forServerURL: activeBookmark?.baseURLString ?? resolvedIdentity?.canonicalServerURL)
    }

    /// Returns `true` if the given server has a cached non-guest session or a remembered password matching `expectedUsername`.
    /// Fails closed when `expectedUsername` is provided and the cached session/password owner is missing or differs.
    public func hasStoredAuthOrPassword(forServerURL serverURL: String, expectedUsername: String? = nil) -> Bool {
        guard let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: serverURL) else {
            return false
        }
        let normalizedExpected = expectedUsername.map(MumboAccountAuthValidation.normalizedUsername) ?? ""
        if let summary = identityCache.summary(forServerURL: canonical), !summary.isGuest {
            if normalizedExpected.isEmpty {
                return true
            }
            if let summaryUsername = summary.username.map(MumboAccountAuthValidation.normalizedUsername),
               !summaryUsername.isEmpty,
               summaryUsername == normalizedExpected {
                return true
            }
        }
        if rememberedPasswordServerURLs.contains(canonical) {
            guard !normalizedExpected.isEmpty else {
                return rememberedPasswordOwnerUsername(for: canonical) != nil
            }
            return rememberedPasswordOwnerUsername(for: canonical) == normalizedExpected
        }
        return false
    }

    public var activeServerLatencyTier: MumboLatencyTier {
        latencyStore.activeServerLatencyTier(activeBookmarkID: activeBookmark?.id)
    }

    public var isConnectedToServer: Bool {
        activeBookmark != nil && serverInfo != nil
    }

    public var isVoiceActive: Bool {
        mediaPlaneState.isVoiceActive
    }

    public var isFullyConnected: Bool {
        controlPlaneState == .connected && mediaPlaneState == .connected
    }

    /// True when loopback playback is currently silenced by local or server deafen.
    public var isLoopbackOutputMuted: Bool {
        isDeafened || isServerDeafened
    }

    /// Non-nil reason describing why `Server` loopback is currently unavailable.
    public var serverLoopbackDisabledReason: String? {
        guard isConnectedToServer, apiClient != nil else {
            return "Connect to a Mumbo server to enable Server loopback."
        }
        guard let enabled = serverInfo?.serverLoopbackEnabled else {
            return "Server loopback is not advertised by this server."
        }
        if !enabled {
            return "Server loopback is disabled by this server's configuration."
        }
        return nil
    }

    public var isServerLoopbackAvailable: Bool {
        serverLoopbackDisabledReason == nil
    }

    /// Strictly redacted loopback state snapshot (never carries JWT tokens or `room_name`).
    public var loopbackStatus: MumboLoopbackStatus {
        MumboLoopbackStatus(
            mode: loopbackMode,
            isActive: isLoopbackActive,
            gain: loopbackGain,
            isOutputMuted: isLoopbackOutputMuted,
            isUplinkPaused: isChannelUplinkPausedForLoopback,
            activeSessionID: activeLoopbackSessionID,
            audioLevel: isLoopbackOutputMuted ? 0.0 : loopbackAudioLevel,
            audioProfile: loopbackAudioProfile,
            telemetry: loopbackTelemetry,
            serverDisabledReason: serverLoopbackDisabledReason,
            errorMessage: loopbackError
        )
    }

    public var connectionHealth: DualPlaneConnectionHealth {
        DualPlaneConnectionHealth(
            controlPlaneState: controlPlaneState,
            mediaPlaneState: mediaPlaneState
        )
    }

    // MARK: - Moderation, Bans, Registered Users & RBAC State

    @Published public private(set) var adminSession: AdminSessionResponse?
    @Published public private(set) var moveTargetParticipant: MumboParticipant?
    @Published public private(set) var adminBans: [AdminBan] = []
    @Published public private(set) var isLoadingBans: Bool = false
    @Published public private(set) var registeredUsers: [RegisteredUser] = []
    @Published public private(set) var registeredUsersTotal: Int = 0
    @Published public private(set) var isLoadingRegisteredUsers: Bool = false
    @Published public private(set) var rbacRoles: [RBACRole] = []
    @Published public private(set) var isLoadingRoles: Bool = false
    @Published public private(set) var adminMediaNodes: [AdminMediaNode] = []
    @Published public private(set) var isLoadingMediaNodes: Bool = false
    @Published public private(set) var moderationError: String?
    @Published public private(set) var moderatorPrioritySpeakerOverrides: [String: Bool] = [:]
    private var adminBearerToken: String?

    public var isAdminAuthenticated: Bool {
        adminSession != nil
    }

    public var adminRole: MumboAdminRole? {
        adminSession?.role
    }

    public var canModerateParticipants: Bool {
        adminSession?.role.canModerate ?? false
    }

    public var canManageIPBans: Bool {
        adminSession?.role.canManageIPBans ?? false
    }

    public var canManageRegisteredUsers: Bool {
        adminSession?.role.canManageRegisteredUsers ?? false
    }

    public var canManageChannelACL: Bool {
        adminSession?.role.canManageChannelACL ?? false
    }

    // MARK: - Dependencies

    public let voiceTransport: VoiceTransport
    public let audioSessionCoordinator: MumboAudioSessionCoordinator
    public let ttsAnnouncer: TTSAnnouncer
    public private(set) var preferences: MumboPreferencesStore
    private let userDefaults: UserDefaults
    private let credentialStore: any MumboSecureCredentialStore
    private let sessionRestoreStore: MumboSessionRestoreStore
    private var identityCache = MumboResolvedIdentityCache()
    private var activeAuthSession: MumboStoredAuthSession?
    private let bookmarksStorageKey: String
    private let recentServersStorageKey: String
    private let apiClientFactory: @Sendable (URL) -> MumboAPIClient
    private let nowProvider: @Sendable () -> Date
    private let presencePollInterval: Duration
    private let serverLatencyPollInterval: Duration
    private let postJoinBackgroundRefreshDelay: Duration
    private let eventReconnectPolicy: MumboReconnectPolicy
    private let eventStreamFactory: @Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error>
    private let supportsAuthenticatedEventStream: Bool
    @Published public private(set) var apiClient: MumboAPIClient?
    private var preferencesCancellables = Set<AnyCancellable>()
    private var isSyncingFromTransport = false
    private var needsResyncFromTransport = false
    private var isSyncingTransmitModeFromPreferences = false
    private var isSyncingShowPTTButtonFromPreferences = false
    private var eventStreamTask: Task<Void, Never>?
    private var controlStreamGeneration: UInt64 = 0
    private var connectGeneration: UInt64 = 0
    private var lastEventID: String?
    private var lastSeenPublicEventID: UInt64 = 0
    private var presencePollTask: Task<Void, Never>?
    private var serverLatencyPollTask: Task<Void, Never>?
    private var serverLatencyPollGeneration: UInt64 = 0
    internal var isEventStreamActive: Bool { eventStreamTask != nil }
    internal var isPresencePollingActive: Bool { presencePollTask != nil }
    internal var isServerLatencyPollingActive: Bool { serverLatencyPollTask != nil }
    internal var isLoopbackTelemetryPollingActive: Bool { loopbackTelemetryTask != nil }
    #if canImport(Network)
    internal var isNetworkPathMonitoringActive: Bool { networkPathObserver != nil }
    #endif
    private var loopbackTelemetryTask: Task<Void, Never>?
    private var loopbackOperationGeneration: UInt64 = 0
    private var toastDismissTask: Task<Void, Never>?
    private var toastCooldown = MumboToastCooldown(cooldownSeconds: 4.0)
    private var networkPathGate = MumboNetworkPathRecoveryGate(minTriggerIntervalSeconds: 1.0)
    private var networkWaitContinuations: [CheckedContinuation<Void, Never>] = []
    #if canImport(Network)
    private var networkPathObserver: MumboNetworkPathObserver?
    #endif
    private var isRestoringOrReconnecting: Bool {
        switch mediaPlaneState {
        case .connecting, .sdkReconnecting, .refreshingToken, .reconnecting:
            return true
        case .disconnected, .connected:
            break
        }
        if case .connecting = voiceTransport.connectionState {
            return true
        }
        return false
    }
    private var previousTTSChannelID: String?
    private var previousRemoteLiveParticipantIDs: Set<String> = []
    private var previousRemoteParticipantNames: [String: String] = [:]

    public var currentServerKey: String? {
        guard let activeBookmark else { return nil }
        let key = ParticipantAudioPreference.canonicalServerKey(
            serverID: serverInfo?.serverID,
            baseURLString: activeBookmark.baseURLString
        )
        return key.isEmpty ? nil : key
    }

    public var currentChannelPrefsServerKey: String? {
        guard let activeBookmark else { return nil }
        let key = MumboServerURLNormalizer.channelPrefsServerKey(baseURLString: activeBookmark.baseURLString)
        return key.isEmpty ? nil : key
    }

    // MARK: - Initialization

    public init(
        voiceTransport: VoiceTransport? = nil,
        audioSessionCoordinator: MumboAudioSessionCoordinator = MumboAudioSessionCoordinator(),
        ttsAnnouncer: TTSAnnouncer? = nil,
        userDefaults: UserDefaults = .standard,
        credentialStore: (any MumboSecureCredentialStore)? = nil,
        preferences: MumboPreferencesStore? = nil,
        bookmarksStorageKey: String = MumboSessionStore.defaultBookmarksStorageKey,
        recentServersStorageKey: String = MumboSessionStore.defaultRecentServersStorageKey,
        sessionRestoreStorageKey: String = MumboSessionRestoreStore.defaultStorageKey,
        presencePollInterval: Duration = .seconds(5),
        serverLatencyPollInterval: Duration = .seconds(1),
        eventReconnectPolicy: MumboReconnectPolicy = MumboReconnectPolicy(
            baseDelaySeconds: 0.25,
            multiplier: 2.0,
            maxDelaySeconds: 15.0,
            maxAttempts: .max,
            jitterFraction: 0.2
        ),
        readCursorDebounceDuration: Duration = .milliseconds(350),
        eventStreamFactory: (@Sendable (MumboAPIClient, String?) -> AsyncThrowingStream<MumboServerEvent, Error>)? = nil,
        authenticatedEventStreamFactory: (@Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error>)? = nil,
        apiClientFactory: @escaping @Sendable (URL) -> MumboAPIClient = { MumboAPIClient(baseURL: $0) },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        avatarCache: MumboAvatarCache = MumboAvatarCache(),
        typingHeartbeatInterval: Duration = .milliseconds(3000),
        typingIdleTimeout: Duration = .milliseconds(4000),
        typingClock: @escaping @Sendable () -> Date = { Date() },
        postJoinBackgroundRefreshDelay: Duration = .milliseconds(275),
        audioMixCoordinator: MumboAudioMixCoordinator? = nil
    ) {
        let resolvedTransport = voiceTransport ?? MockVoiceTransport()
        self.voiceTransport = resolvedTransport
        let resolvedAudioMixCoordinator = audioMixCoordinator ?? MumboAudioMixCoordinator()
        self.audioMixCoordinator = resolvedAudioMixCoordinator
        let mixDriver = VoiceTransportAudioMixDriver(transport: resolvedTransport)
        self.audioMixTransportDriver = mixDriver
        resolvedAudioMixCoordinator.setTransportDriver(mixDriver)
        self.audioSessionCoordinator = audioSessionCoordinator
        let resolvedPreferences = preferences ?? MumboPreferencesStore(userDefaults: userDefaults)
        self.userDefaults = userDefaults
        self.credentialStore = credentialStore ?? MumboKeychainCredentialStore()
        self.sessionRestoreStore = MumboSessionRestoreStore(
            userDefaults: userDefaults,
            storageKey: sessionRestoreStorageKey
        )
        self.preferences = resolvedPreferences
        self.ttsAnnouncer = ttsAnnouncer ?? TTSAnnouncer(configuration: resolvedPreferences.ttsConfiguration)
        self.bookmarksStorageKey = bookmarksStorageKey
        self.recentServersStorageKey = recentServersStorageKey
        self.presencePollInterval = presencePollInterval
        self.serverLatencyPollInterval = serverLatencyPollInterval
        self.postJoinBackgroundRefreshDelay = postJoinBackgroundRefreshDelay
        self.eventReconnectPolicy = eventReconnectPolicy
        self.readCursorDebounceDuration = readCursorDebounceDuration
        self.typingHeartbeatInterval = typingHeartbeatInterval
        self.typingIdleTimeout = typingIdleTimeout
        self.typingClock = typingClock
        if let authenticatedEventStreamFactory {
            self.eventStreamFactory = authenticatedEventStreamFactory
            self.supportsAuthenticatedEventStream = true
        } else if let eventStreamFactory {
            self.eventStreamFactory = { client, lastID, _ in
                eventStreamFactory(client, lastID)
            }
            self.supportsAuthenticatedEventStream = false
        } else {
            self.eventStreamFactory = { client, lastID, bearerToken in
                client.streamEvents(lastEventID: lastID, bearerToken: bearerToken)
            }
            self.supportsAuthenticatedEventStream = true
        }
        self.apiClientFactory = apiClientFactory
        self.nowProvider = nowProvider
        self.avatarCache = avatarCache
        self.bookmarks = Self.loadBookmarks(from: userDefaults, key: bookmarksStorageKey)
        self.recentServers = Self.loadRecentServers(from: userDefaults, key: recentServersStorageKey)
        self.accountPasswordOwners = userDefaults.dictionary(forKey: "\(bookmarksStorageKey).accountPasswordOwners") as? [String: String] ?? [:]

        self.voiceTransport.onStateChange = { [weak self] in
            self?.syncFromTransport()
        }
        self.voiceTransport.onTelemetryChange = { [weak self] in
            self?.syncTelemetryFromTransport()
        }
        self.voiceTransport.onMediaStateChange = { [weak self] in
            self?.syncMediaFromTransport()
        }
        self.voiceTransport.onRecordingStateChange = { [weak self] recording in
            guard let self else { return }
            self.isRecording = recording
        }
        self.voiceTransport.onAudioRouteFallback = { [weak self] message in
            self?.showToast(message, type: .info, cooldownKey: "audio-route-fallback")
        }
        self.voiceTransport.onAudioHealthWarning = { [weak self] message in
            self?.showToast(message, type: .info, cooldownKey: "audio-health-warning")
        }
        self.voiceTransport.onE2EEStateChange = { [weak self] state in
            self?.syncE2EEFromTransport(clearErrorOnActive: true)
            if state == .active || state == .keyMismatch {
                self?.audioMixCoordinator.handleE2EEActivated()
            }
        }
        self.voiceTransport.onDownlinkAudioMixEvent = { [weak self] event in
            self?.audioMixCoordinator.handleTransportEvent(event)
        }
        self.audioMixCoordinator.onStatusChange = { [weak self] status in
            guard let self else { return }
            if self.downlinkAudioStatus != status {
                self.downlinkAudioStatus = status
            }
        }
        self.audioMixCoordinator.onAutoSplitForPlugins = { [weak self] identity in
            guard let self else { return }
            self.showToast(
                "Split from server mix to apply local effects",
                type: .info,
                cooldownKey: "audio-mix-autosplit-\(identity)"
            )
        }
        self.downlinkAudioStatus = self.audioMixCoordinator.currentStatus
        self.voiceTransport.onE2EEKeyRotation = { [weak self] _ in
            self?.syncE2EEFromTransport(clearErrorOnActive: true)
        }
        self.voiceTransport.onE2EEDecryptionFailure = { [weak self] event in
            self?.handleE2EEDecryptionFailure(event)
        }
        self.voiceTransport.onChatMessageReceived = { [weak self] message in
            self?.appendChatMessage(message)
        }
        self.voiceTransport.onTextStreamReceived = { [weak self] message in
            self?.appendTextStream(message)
        }
        self.voiceTransport.onByteStreamReceived = { [weak self] message in
            self?.appendByteStream(message)
        }
        self.voiceTransport.onLoopbackTelemetryUpdate = { [weak self] telemetry in
            guard let self else { return }
            self.audioTelemetry.updateLoopbackTelemetry(telemetry)
        }
        if ttsAnnouncer == nil {
            self.ttsAnnouncer.setSessionStateProvider { [weak self] in
                guard let self else { return .idle }
                return self.currentTTSSessionState()
            }
        }
        syncFromTransport()
        observePreferences()
        syncPreferencesToTransport()
    }

    private func currentTTSSessionState() -> TTSAudioSessionState {
        let mode = audioSessionCoordinator.currentMode
        return TTSAudioSessionState(
            categoryMode: mode,
            isPlayAndRecordActive: mode != .idleAmbient,
            isLocalDeafened: isDeafened || isServerDeafened,
            isLocalMuted: isMuted || isServerMuted
        )
    }

    deinit {
        eventStreamTask?.cancel()
        presencePollTask?.cancel()
        serverLatencyPollTask?.cancel()
        loopbackTelemetryTask?.cancel()
        toastDismissTask?.cancel()
        #if canImport(Network)
        networkPathObserver?.stop()
        #endif
    }

    // MARK: - Live Network Path Monitoring (Signal-Only)

    /// Starts observing live `NWPathMonitor` updates without ever tearing down active calls.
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

    /// Handles connectivity availability transitions.
    /// Never tears down an active voice session on Wi-Fi <-> cellular or offline flaps;
    /// pauses control-plane retries while offline and wakes them when connectivity returns.
    public func handleNetworkPathChanged(isAvailable: Bool) {
        let wasAvailable = isNetworkAvailable
        isNetworkAvailable = isAvailable
        guard isAvailable else { return }

        if !wasAvailable || !networkWaitContinuations.isEmpty {
            let waiting = !networkWaitContinuations.isEmpty
            if waiting && networkPathGate.shouldTriggerImmediateReconnect(
                isNetworkAvailable: true,
                isWaitingToReconnect: true,
                now: Date()
            ) {
                resumeNetworkWaiters()
            } else if waiting && !wasAvailable {
                resumeNetworkWaiters()
            }
        }
    }

    private func waitForNetworkAvailability() async {
        guard !isNetworkAvailable, !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isNetworkAvailable || Task.isCancelled {
                    continuation.resume()
                    return
                }
                networkWaitContinuations.append(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeNetworkWaiters()
            }
        }
    }

    private func resumeNetworkWaiters() {
        guard !networkWaitContinuations.isEmpty else { return }
        let pending = networkWaitContinuations
        networkWaitContinuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    // MARK: - Persisted Session Restoration (per `(server_key, identity)`)

    public func savedRestoreTarget(forServerKey serverKey: String, identity: String) -> MumboSessionRestoreTarget? {
        sessionRestoreStore.load(serverKey: serverKey, identity: identity)
    }

    private func persistRestoreTarget(channelID: String) {
        guard let serverKey = currentServerKey,
              let bookmark = activeBookmark else {
            return
        }
        let target = MumboSessionRestoreTarget(
            canonicalServerURL: bookmark.baseURLString,
            serverKey: serverKey,
            identity: bookmark.identity,
            channelID: channelID,
            displayName: bookmark.displayName,
            wasMuted: savedIntentMuted || savedIntentDeafened,
            wasDeafened: savedIntentDeafened
        )
        sessionRestoreStore.save(target, serverKey: serverKey, identity: bookmark.identity)
    }

    private func persistAudioIntent(muted: Bool, deafened: Bool) {
        savedIntentDeafened = deafened
        savedIntentMuted = muted || deafened
        guard let serverKey = currentServerKey,
              let bookmark = activeBookmark else {
            return
        }
        sessionRestoreStore.updateAudioIntent(
            serverKey: serverKey,
            identity: bookmark.identity,
            wasMuted: savedIntentMuted,
            wasDeafened: savedIntentDeafened,
            fallbackCanonicalServerURL: bookmark.baseURLString,
            fallbackChannelID: activeChannelID ?? "",
            fallbackDisplayName: bookmark.displayName
        )
    }

    private func restorePersistedAudioIntent(forServerKey serverKey: String, identity: String) {
        guard let saved = sessionRestoreStore.load(serverKey: serverKey, identity: identity) else {
            savedIntentMuted = false
            savedIntentDeafened = false
            isDeafened = false
            isMuted = false
            return
        }
        savedIntentDeafened = saved.wasDeafened
        savedIntentMuted = saved.wasMuted || saved.wasDeafened
        isDeafened = savedIntentDeafened
        isMuted = savedIntentMuted
    }

    private struct SpeculativeJoinTokenAttempt {
        let channelID: String
        let bookmarkBaseURL: String
        let identity: String
        let hasBearerToken: Bool
        let preferredAudioMixMode: MumboDownlinkAudioMode
        let task: Task<(response: JoinTokenResponse, serverTiming: MumboTokenServerTiming?, elapsedMs: Double)?, Never>
    }

    /// Rejoins the last saved channel for the active `(server_key, identity)` if present,
    /// silently falling back to `root` with a toast when the channel was deleted or forbidden.
    @discardableResult
    public func restoreLastChannel(fallbackToRoot: Bool = true) async -> Bool {
        await restoreLastChannel(fallbackToRoot: fallbackToRoot, speculativeAttempt: nil, serverConnectMs: nil)
    }

    @discardableResult
    private func restoreLastChannel(
        fallbackToRoot: Bool,
        speculativeAttempt: SpeculativeJoinTokenAttempt?,
        serverConnectMs: Double?
    ) async -> Bool {
        guard !isCredentialStoreLocked else {
            speculativeAttempt?.task.cancel()
            showToast(
                "Secure storage is locked — unlock before joining to preserve your identity.",
                type: .info,
                cooldownKey: "credential-store-locked"
            )
            return false
        }
        guard let serverKey = currentServerKey,
              let bookmark = activeBookmark,
              let info = serverInfo else {
            speculativeAttempt?.task.cancel()
            return false
        }
        let rootChannel = channels.first(where: { $0.id == info.rootChannelID }) ?? channels.first
        guard let saved = sessionRestoreStore.load(serverKey: serverKey, identity: bookmark.identity) else {
            guard fallbackToRoot, let rootChannel else {
                speculativeAttempt?.task.cancel()
                return false
            }
            let matchingSpeculative = speculativeAttempt.flatMap { attempt -> SpeculativeJoinTokenAttempt? in
                if attempt.channelID == rootChannel.id,
                   attempt.bookmarkBaseURL == bookmark.baseURLString,
                   attempt.identity == bookmark.identity {
                    return attempt
                }
                attempt.task.cancel()
                return nil
            }
            return await performJoinChannel(
                rootChannel,
                password: nil,
                isUserInitiated: false,
                speculativeAttempt: matchingSpeculative,
                serverConnectMs: serverConnectMs
            )
        }

        savedIntentDeafened = saved.wasDeafened
        savedIntentMuted = saved.wasMuted || saved.wasDeafened
        isDeafened = savedIntentDeafened
        isMuted = savedIntentMuted

        if let savedChannel = channels.first(where: { $0.id == saved.channelID }) {
            let matchingSpeculative = speculativeAttempt.flatMap { attempt -> SpeculativeJoinTokenAttempt? in
                if attempt.channelID == savedChannel.id,
                   attempt.bookmarkBaseURL == bookmark.baseURLString,
                   attempt.identity == bookmark.identity {
                    return attempt
                }
                attempt.task.cancel()
                return nil
            }
            let joined = await performJoinChannel(
                savedChannel,
                password: nil,
                isUserInitiated: false,
                speculativeAttempt: matchingSpeculative,
                serverConnectMs: serverConnectMs
            )
            if joined {
                return true
            }
            if fallbackToRoot,
               let rootChannel,
               rootChannel.id != savedChannel.id {
                let fallbackJoined = await performJoinChannel(
                    rootChannel,
                    password: nil,
                    isUserInitiated: false,
                    speculativeAttempt: nil,
                    serverConnectMs: serverConnectMs
                )
                if fallbackJoined {
                    showToast("Previous channel unavailable; joined \(rootChannel.name).", type: .info)
                }
                return fallbackJoined
            }
            return false
        }

        speculativeAttempt?.task.cancel()
        guard fallbackToRoot, let rootChannel else { return false }
        let fallbackJoined = await performJoinChannel(
            rootChannel,
            password: nil,
            isUserInitiated: false,
            speculativeAttempt: nil,
            serverConnectMs: serverConnectMs
        )
        if fallbackJoined {
            showToast("Previous channel was deleted; joined \(rootChannel.name).", type: .info)
        }
        return fallbackJoined
    }

    /// Rebinds the session store to a shared UI `MumboPreferencesStore` so ducking
    /// and persisted per-user audio settings stay synchronized in real time.
    public func bindPreferences(_ preferences: MumboPreferencesStore) {
        guard self.preferences !== preferences else { return }
        self.preferences = preferences
        observePreferences()
        syncPreferencesToTransport()
        if let serverKey = currentServerKey {
            loadPersistedParticipantSocialPreferences(forServerKey: serverKey)
            loadPersistedParticipantAudio(forServerKey: serverKey)
            Task { [weak self] in
                guard let self else { return }
                await self.replayParticipantAudioToTransport()
            }
        }
        if let activeBookmark {
            loadPersistedChannelDisplayPreferences(forServerURL: activeBookmark.baseURLString)
        }
        showHiddenChannels = preferences.showHiddenChannels
    }

    private func observePreferences() {
        preferencesCancellables.removeAll()
        preferences.$prioritySpeakerDuckingEnabled
            .combineLatest(preferences.$prioritySpeakerDuckFactor)
            .sink { [weak self] enabled, factor in
                self?.voiceTransport.setPrioritySpeakerDuckingConfig(
                    PrioritySpeakerDuckingConfig(isEnabled: enabled, duckFactor: factor)
                )
            }
            .store(in: &preferencesCancellables)
        preferences.$participantSocialPreferencesByServer
            .sink { [weak self] allByServer in
                guard let self, let serverKey = self.currentServerKey else { return }
                let updated = allByServer[serverKey] ?? [:]
                if self.participantSocialPreferences != updated {
                    self.participantSocialPreferences = updated
                }
            }
            .store(in: &preferencesCancellables)
        preferences.$downlinkAudioMode
            .removeDuplicates()
            .sink { [weak self] mode in
                guard let self, !self.isSyncingDownlinkModeFromPreferences else { return }
                self.audioMixCoordinator.requestModeSwitch(to: mode)
            }
            .store(in: &preferencesCancellables)
        preferences.$manualSplitParticipantIDsByServer
            .sink { [weak self] allByServer in
                guard let self, let serverKey = self.currentServerKey else { return }
                let updated = allByServer[serverKey] ?? []
                if self.manualSplitParticipantIDs != updated {
                    self.manualSplitParticipantIDs = updated
                }
            }
            .store(in: &preferencesCancellables)
        preferences.$globalOutputVolume
            .sink { [weak self] volume in
                self?.voiceTransport.setGlobalOutputVolume(volume)
            }
            .store(in: &preferencesCancellables)
        preferences.$speakerOutputPreferred
            .sink { [weak self] preferred in
                self?.voiceTransport.setSpeakerOutputPreferred(preferred)
            }
            .store(in: &preferencesCancellables)

        preferences.$showHiddenChannels
            .sink { [weak self] show in
                if self?.showHiddenChannels != show {
                    self?.showHiddenChannels = show
                }
            }
            .store(in: &preferencesCancellables)

        preferences.$vadLowerThreshold
            .combineLatest(preferences.$vadUpperThreshold, preferences.$vadSilenceHoldMs)
            .sink { [weak self] lower, upper, holdMs in
                self?.voiceTransport.setVADConfiguration(
                    MumboVADConfiguration(
                        lowerThreshold: lower,
                        upperThreshold: upper,
                        holdDurationSeconds: Double(holdMs) / 1_000.0
                    )
                )
            }
            .store(in: &preferencesCancellables)

        preferences.$inputMicGainPercent
            .sink { [weak self] percent in
                self?.voiceTransport.setInputMicGain(
                    MumboMicGainLimiter.sanitizeGain(Float(percent / 100.0))
                )
            }
            .store(in: &preferencesCancellables)

        preferences.$autoGainControlEnabled
            .sink { [weak self] enabled in
                self?.voiceTransport.setPostVADAGCEnabled(enabled)
            }
            .store(in: &preferencesCancellables)

        preferences.$inputChannelMapping
            .removeDuplicates()
            .sink { [weak self] mapping in
                guard let self else { return }
                let clamped = self.selectedInputDeviceChannelCount > 0
                    ? mapping.clamped(forDeviceChannelCount: self.selectedInputDeviceChannelCount)
                    : mapping
                guard self.voiceTransport.inputChannelMapping != clamped else { return }
                self.voiceTransport.setInputChannelMapping(clamped)
            }
            .store(in: &preferencesCancellables)

        preferences.$transmitMode
            .removeDuplicates()
            .sink { [weak self] mode in
                guard let self, self.transmitMode != mode else { return }
                self.isSyncingTransmitModeFromPreferences = true
                defer { self.isSyncingTransmitModeFromPreferences = false }
                self.transmitMode = mode
            }
            .store(in: &preferencesCancellables)

        preferences.$showPTTButton
            .removeDuplicates()
            .sink { [weak self] show in
                guard let self, self.showPTTButton != show else { return }
                self.isSyncingShowPTTButtonFromPreferences = true
                defer { self.isSyncingShowPTTButtonFromPreferences = false }
                self.showPTTButton = show
            }
            .store(in: &preferencesCancellables)

        preferences.$autoReconnectEnabled
            .combineLatest(preferences.$forceRelayEnabled)
            .sink { [weak self] autoReconnect, forceRelay in
                guard let self else { return }
                var next = self.voiceTransport.connectionOptions
                next.autoReconnect = autoReconnect
                next.forceRelay = forceRelay
                self.voiceTransport.connectionOptions = next
            }
            .store(in: &preferencesCancellables)

        preferences.$audioBitrateBps
            .combineLatest(
                preferences.$hiResAudioEnabled,
                preferences.$voiceProcessingEnabled,
                preferences.$nonDuckingVoiceModeEnabled
            )
            .combineLatest(preferences.$voiceEnhancementTier)
            .sink { [weak self] audioTuple, voiceEnhancementTier in
                let (bitrateBps, hiResEnabled, voiceProcessingEnabled, nonDuckingVoiceModeEnabled) = audioTuple
                self?.voiceTransport.setAudioQualityPreferences(
                    UserAudioQualityPreferences(
                        targetBitrateBps: bitrateBps,
                        hiResAudioEnabled: hiResEnabled,
                        voiceProcessingEnabled: voiceProcessingEnabled,
                        voiceEnhancementTier: voiceEnhancementTier,
                        preferNonDuckingVoiceMode: nonDuckingVoiceModeEnabled
                    )
                )
            }
            .store(in: &preferencesCancellables)

        preferences.$ttsEnabled
            .combineLatest(preferences.$ttsEnabledEvents, preferences.$ttsAutoDetectLanguage)
            .sink { [weak self] enabled, events, autoDetect in
                self?.ttsAnnouncer.updateConfiguration(
                    TTSConfiguration(
                        isEnabled: enabled,
                        enabledEvents: events,
                        autoDetectLanguage: autoDetect
                    )
                )
            }
            .store(in: &preferencesCancellables)
    }

    private func syncPreferencesToTransport() {
        syncDuckingConfigToTransport()
        var nextOptions = voiceTransport.connectionOptions
        nextOptions.autoReconnect = preferences.autoReconnectEnabled
        nextOptions.forceRelay = preferences.forceRelayEnabled
        voiceTransport.connectionOptions = nextOptions
        ttsAnnouncer.updateConfiguration(preferences.ttsConfiguration)
        voiceTransport.setVADConfiguration(preferences.vadConfiguration)
        voiceTransport.setInputMicGain(preferences.inputMicGain)
        voiceTransport.setPostVADAGCEnabled(preferences.autoGainControlEnabled)
        let clampedInputChannelMapping = selectedInputDeviceChannelCount > 0
            ? preferences.inputChannelMapping.clamped(forDeviceChannelCount: selectedInputDeviceChannelCount)
            : preferences.inputChannelMapping
        if voiceTransport.inputChannelMapping != clampedInputChannelMapping {
            voiceTransport.setInputChannelMapping(clampedInputChannelMapping)
        }
        voiceTransport.setAudioQualityPreferences(preferences.audioQualityPreferences)
        if transmitMode != preferences.transmitMode {
            transmitMode = preferences.transmitMode
        } else {
            voiceTransport.setTransmitMode(transmitMode)
        }
        if showPTTButton != preferences.showPTTButton {
            showPTTButton = preferences.showPTTButton
        }
    }

    private func syncDuckingConfigToTransport() {
        voiceTransport.setPrioritySpeakerDuckingConfig(
            PrioritySpeakerDuckingConfig(
                isEnabled: preferences.prioritySpeakerDuckingEnabled,
                duckFactor: preferences.prioritySpeakerDuckFactor
            )
        )
        voiceTransport.setGlobalOutputVolume(preferences.globalOutputVolume)
        voiceTransport.setSpeakerOutputPreferred(preferences.speakerOutputPreferred)
    }

    private func syncPrioritySpeakerOverridesToTransport() {
        guard let activeChannelID else {
            voiceTransport.setPrioritySpeakerOverrides([])
            return
        }
        var ids = Set(
            serverParticipants
                .filter { $0.channelID == activeChannelID && $0.isPrioritySpeaker }
                .map(\.identity)
        )
        for (identity, enabled) in moderatorPrioritySpeakerOverrides {
            if enabled {
                ids.insert(identity)
            } else {
                ids.remove(identity)
            }
        }
        voiceTransport.setPrioritySpeakerOverrides(ids)
    }

    // MARK: - Computed Channel Tree & Presence Merging

    /// Structural participant map for SwiftUI sidebar rendering.
    ///
    /// Keeps every `MumboParticipant` stripped of volatile 30 Hz talking/level telemetry
    /// (`talkingState == .passive`, `audioLevel == 0.0`) via `MumboAudioTelemetryStore.stripTelemetry(from:)`
    /// so sidebar snapshots never bake stale green speaking highlights when `MumboAudioTelemetryStore`
    /// updates independently of `MumboSessionStore.objectWillChange`.
    public var structuralParticipantsByChannel: [String: [MumboParticipant]] {
        buildParticipantsByChannel(includeAudioTelemetry: false)
    }

    public var participantsByChannel: [String: [MumboParticipant]] {
        buildParticipantsByChannel(includeAudioTelemetry: true)
    }

    private func buildParticipantsByChannel(includeAudioTelemetry: Bool) -> [String: [MumboParticipant]] {
        var grouped: [String: [MumboParticipant]] = [:]
        let localIdentity = effectiveLocalIdentity

        let hasLiveRoom: Bool = {
            if case .connected = connectionState, activeChannelID != nil {
                return true
            }
            return false
        }()

        let presencePriorityByID: [String: Bool] = {
            guard let activeChannelID else { return [:] }
            return Dictionary(
                serverParticipants
                    .filter { $0.channelID == activeChannelID }
                    .map { ($0.identity, $0.isPrioritySpeaker) },
                uniquingKeysWith: { $0 || $1 }
            )
        }()

        for participant in serverParticipants {
            if hasLiveRoom, participant.channelID == activeChannelID {
                continue
            }
            let isSelf = (participant.identity == localIdentity)
            let serverDeafened = participant.isServerDeafened
            let serverMuted = participant.isServerMuted || serverDeafened
            let built = MumboParticipant(
                id: participant.identity,
                displayName: participant.displayName,
                channelID: participant.channelID,
                isMuted: participant.isMuted || serverMuted,
                isDeafened: serverDeafened,
                isServerMuted: serverMuted,
                isServerDeafened: serverDeafened,
                talkingState: .passive,
                isSelf: isSelf,
                isLocalMuted: isSelf ? false : locallyMutedParticipantIDs.contains(participant.identity),
                localVolume: isSelf ? 1.0 : (participantVolumes[participant.identity] ?? 1.0),
                audioLevel: 0.0,
                attributes: participant.attributes,
                isHidden: participant.hidden,
                isAgent: participant.agent,
                isRecorder: participant.recorder,
                isPrioritySpeaker: moderatorPrioritySpeakerOverrides[participant.identity] ?? participant.isPrioritySpeaker
            )
            grouped[participant.channelID, default: []].append(
                includeAudioTelemetry ? built : MumboAudioTelemetryStore.stripTelemetry(from: built)
            )
        }

        if hasLiveRoom, let activeChannelID {
            let serverModByID: [String: PresenceParticipant] = Dictionary(
                serverParticipants
                    .filter { $0.channelID == activeChannelID }
                    .map { ($0.identity, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            grouped[activeChannelID] = liveParticipants.map { participant in
                let isSelf = participant.isSelf || (participant.id == localIdentity)
                let resolvedChannelID = participant.channelID.isEmpty ? activeChannelID : participant.channelID
                let serverEntry = serverModByID[participant.id]
                let serverDeafened = participant.isServerDeafened || (serverEntry?.isServerDeafened ?? false)
                let serverMuted = participant.isServerMuted || (serverEntry?.isServerMuted ?? false) || serverDeafened
                let effectiveMuted = participant.isMuted || serverMuted
                let effectiveDeafened = participant.isDeafened || serverDeafened
                let effectiveTalking: MumboTalkingState = if includeAudioTelemetry {
                    (effectiveMuted || effectiveDeafened || serverMuted || serverDeafened)
                        ? .passive
                        : (audioTelemetry.isSpeaking(participant.id) ? .talking : .passive)
                } else {
                    .passive
                }
                let effectiveAudioLevel: Float = if includeAudioTelemetry {
                    (effectiveTalking == .passive && effectiveMuted)
                        ? 0.0
                        : audioTelemetry.audioLevel(for: participant.id)
                } else {
                    0.0
                }
                let isPriority = moderatorPrioritySpeakerOverrides[participant.id]
                    ?? (participant.isPrioritySpeaker || (presencePriorityByID[participant.id] ?? false))
                let built = MumboParticipant(
                    id: participant.id,
                    displayName: participant.displayName,
                    channelID: resolvedChannelID,
                    isMuted: effectiveMuted,
                    isDeafened: effectiveDeafened,
                    isServerMuted: serverMuted,
                    isServerDeafened: serverDeafened,
                    talkingState: effectiveTalking,
                    isSelf: isSelf,
                    isLocalMuted: isSelf ? false : (locallyMutedParticipantIDs.contains(participant.id) || participant.isLocalMuted),
                    localVolume: isSelf ? 1.0 : (participantVolumes[participant.id] ?? participant.localVolume),
                    audioLevel: effectiveAudioLevel,
                    attributes: participant.attributes,
                    isHidden: participant.isHidden,
                    isAgent: participant.isAgent,
                    isRecorder: participant.isRecorder,
                    isPrioritySpeaker: isPriority
                )
                return includeAudioTelemetry ? built : MumboAudioTelemetryStore.stripTelemetry(from: built)
            }
        }

        for key in grouped.keys {
            grouped[key]?.sort { lhs, rhs in
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }
        }

        return grouped
    }

    public var channelTree: [MumboChannelNode] {
        MumboChannelNode.buildTree(from: channels)
    }

    public var filteredChannelTree: [MumboChannelNode] {
        MumboChannelNode.filter(
            channelTree,
            participantsByChannel: participantsByChannel,
            query: channelFilterText
        )
    }

    public var orderedChannelSections: OrderedChannelSections {
        MumboChannelNode.orderWithPinAndHide(
            channels: channels,
            pinnedIDs: pinnedChannelIDs,
            hiddenIDs: hiddenChannelIDs,
            showHidden: showHiddenChannels
        )
    }

    public var filteredOrderedChannelSections: OrderedChannelSections {
        let sections = orderedChannelSections
        let trimmed = channelFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sections }
        let grouped = participantsByChannel
        let filteredPinned = sections.pinned.filter { channel in
            if channel.name.localizedCaseInsensitiveContains(trimmed)
                || channel.description.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            return (grouped[channel.id] ?? []).contains { participant in
                participant.displayName.localizedCaseInsensitiveContains(trimmed)
                    || participant.id.localizedCaseInsensitiveContains(trimmed)
            }
        }
        let filteredTree = MumboChannelNode.filter(
            sections.tree,
            participantsByChannel: grouped,
            query: trimmed
        )
        return OrderedChannelSections(pinned: filteredPinned, tree: filteredTree)
    }

    public var hiddenChannelCount: Int {
        let visibleIDs = Set(channels.map(\.id))
        return hiddenChannelIDs.intersection(visibleIDs).count
    }

    public func isChannelPinned(_ channelID: String) -> Bool {
        pinnedChannelIDs.contains(channelID)
    }

    public func isChannelHidden(_ channelID: String) -> Bool {
        hiddenChannelIDs.contains(channelID)
    }

    public func setChannelPinned(_ channelID: String, pinned: Bool) {
        if let activeBookmark {
            preferences.setChannelPinned(serverURL: activeBookmark.baseURLString, channelID: channelID, pinned: pinned)
            loadPersistedChannelDisplayPreferences(forServerURL: activeBookmark.baseURLString)
            return
        }
        if pinned {
            pinnedChannelIDs.insert(channelID)
            hiddenChannelIDs.remove(channelID)
        } else {
            pinnedChannelIDs.remove(channelID)
        }
    }

    public func togglePinChannel(_ channelID: String) {
        setChannelPinned(channelID, pinned: !pinnedChannelIDs.contains(channelID))
    }

    public func setChannelHidden(_ channelID: String, hidden: Bool) {
        let rootID = serverInfo?.rootChannelID ?? "root"
        if hidden && channelID == rootID {
            showToast("The root channel cannot be hidden.", type: .error)
            return
        }
        if let activeBookmark {
            preferences.setChannelHidden(serverURL: activeBookmark.baseURLString, channelID: channelID, hidden: hidden)
            loadPersistedChannelDisplayPreferences(forServerURL: activeBookmark.baseURLString)
            return
        }
        if hidden {
            hiddenChannelIDs.insert(channelID)
            pinnedChannelIDs.remove(channelID)
        } else {
            hiddenChannelIDs.remove(channelID)
        }
    }

    public func toggleHideChannel(_ channelID: String) {
        setChannelHidden(channelID, hidden: !hiddenChannelIDs.contains(channelID))
    }

    public func setShowHiddenChannels(_ show: Bool) {
        showHiddenChannels = show
        preferences.showHiddenChannels = show
    }

    public func toggleShowHiddenChannels() {
        setShowHiddenChannels(!showHiddenChannels)
    }

    public func activeChannel() -> MumboChannel? {
        guard let activeChannelID else { return nil }
        return channels.first(where: { $0.id == activeChannelID })
    }

    public func childCount(of channelID: String) -> Int {
        channels.filter { $0.parentID == channelID }.count
    }

    public func chatMessages(for channelID: String) -> [MumboChatMessage] {
        let messages = chatMessagesByChannel[channelID] ?? []
        return messages.filter { message in
            message.kind == .systemEvent || !shouldSuppressMessage(from: message.senderID)
        }
    }

    public func directMessages(for peerIdentity: String) -> [MumboChatMessage] {
        let messages = directMessagesByPeer[peerIdentity] ?? []
        return messages.filter { !shouldSuppressMessage(from: $0.senderID) }
    }

    /// Returns public channel messages only (excluding ignored users).
    /// Cross-channel 1:1 direct messages are isolated in `directMessages(for:)` and never merged here.
    public func timelineMessages(for channelID: String) -> [MumboChatMessage] {
        chatMessages(for: channelID)
    }

    public func unreadCount(forChannel channelID: String) -> Int {
        unreadCountsByChannel[channelID] ?? 0
    }

    public func unreadMentionCount(forChannel channelID: String) -> Int {
        unreadMentionCountsByChannel[channelID] ?? 0
    }

    public func mentionCandidates(
        for channelID: String,
        isDirectMessage: Bool,
        allDisplayName: String = "All"
    ) -> [MumboMentionCandidate] {
        let localID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
        var rawCandidates: [MumboMentionCandidate] = []

        func makeCandidate(
            identity: String,
            serverDisplayName: String?,
            isInActiveChannel: Bool,
            isOnline: Bool,
            profile: MumboUserProfile?
        ) -> MumboMentionCandidate? {
            let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { return nil }
            if let localID, !localID.isEmpty, trimmedID.lowercased() == localID.lowercased() {
                return nil
            }
            let social = participantSocialPreferences[trimmedID]
            let trimmedServer = serverDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let baseName = trimmedServer.isEmpty ? (profile?.displayName ?? trimmedID) : trimmedServer
            let resolvedDisplay = social?.resolvedDisplayLabel(serverDisplayName: baseName) ?? baseName
            let resolvedETag = avatarVersionsByID[trimmedID] ?? profile?.avatarETag
            let hasAvatar = (profile?.hasAvatar == true) || (resolvedETag != nil)
            return MumboMentionCandidate(
                identity: trimmedID,
                displayName: resolvedDisplay,
                alias: social?.note,
                isAll: false,
                isInActiveChannel: isInActiveChannel,
                isOnline: isOnline,
                hasAvatar: hasAvatar,
                avatarETag: resolvedETag
            )
        }

        // 1. Active channel participants
        for participant in participantsByChannel[channelID] ?? [] {
            if let candidate = makeCandidate(
                identity: participant.id,
                serverDisplayName: participant.displayName,
                isInActiveChannel: true,
                isOnline: true,
                profile: userProfilesByID[participant.id]
            ) {
                rawCandidates.append(candidate)
            }
        }

        // 2. Other online server participants
        for participant in serverParticipants {
            let inChannel = (participant.channelID == channelID)
            if let candidate = makeCandidate(
                identity: participant.identity,
                serverDisplayName: participant.displayName,
                isInActiveChannel: inChannel,
                isOnline: true,
                profile: userProfilesByID[participant.identity]
            ) {
                rawCandidates.append(candidate)
            }
        }

        // 3. Recent senders from loaded channel history
        for message in (chatMessagesByChannel[channelID] ?? []).reversed() where message.kind != .systemEvent {
            if let candidate = makeCandidate(
                identity: message.senderID,
                serverDisplayName: message.senderName,
                isInActiveChannel: false,
                isOnline: false,
                profile: userProfilesByID[message.senderID]
            ) {
                rawCandidates.append(candidate)
            }
        }

        return MumboMentionParser.rankCandidates(
            rawCandidates,
            query: "",
            isDirectMessage: isDirectMessage,
            allDisplayName: allDisplayName,
            maxResults: 200
        )
    }

    public func unreadCount(forDirectPeer peerIdentity: String) -> Int {
        directUnreadCountsByPeer[peerIdentity] ?? 0
    }

    public var totalUnreadCount: Int {
        unreadTracker.totalCount
    }

    /// Total unread channel mentions plus unread direct messages (for Dock/app icon badge).
    public var totalUnreadBadgeCount: Int {
        unreadMentionCountsByChannel.values.reduce(0, +) + directUnreadCountsByPeer.values.reduce(0, +)
    }

    public func isChannelFocusedForNotifications(_ channelID: String) -> Bool {
        isApplicationActive
            && isConversationSurfaceVisible
            && focusedDirectPeerID == nil
            && focusedChannelID == channelID
    }

    public func isDirectPeerFocusedForNotifications(_ peerIdentity: String) -> Bool {
        isApplicationActive
            && isConversationSurfaceVisible
            && focusedDirectPeerID == peerIdentity
    }

    public func isFocusedChannelEligibleForAutoRead(_ channelID: String) -> Bool {
        let trimmed = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return isApplicationActive
            && isConversationSurfaceVisible
            && isFocusedConversationPinnedToBottom
            && focusedDirectPeerID == nil
            && focusedChannelID == trimmed
    }

    public func isFocusedDirectPeerEligibleForAutoRead(_ peerIdentity: String) -> Bool {
        let trimmed = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return isApplicationActive
            && isConversationSurfaceVisible
            && isFocusedConversationPinnedToBottom
            && focusedDirectPeerID == trimmed
    }

    /// Updates whether the focused conversation timeline is pinned to the bottom.
    /// Re-entering the bottom advances the read cursor and clears unread state when eligible.
    public func setFocusedConversationPinnedToBottom(_ isPinned: Bool) {
        guard isFocusedConversationPinnedToBottom != isPinned else { return }
        isFocusedConversationPinnedToBottom = isPinned
        if isPinned {
            reportLatestReadForFocusedConversationIfEligible()
        }
    }

    /// Returns the latest server-backed readable message in `candidates` (preferring highest positive `seq`).
    public static func latestReadableMessage(in candidates: [MumboChatMessage]) -> MumboChatMessage? {
        let readable = candidates.filter {
            !($0.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        guard !readable.isEmpty else { return nil }
        if let bestWithSeq = readable
            .filter({ ($0.seq ?? 0) > 0 })
            .max(by: { ($0.seq ?? 0) < ($1.seq ?? 0) }) {
            return bestWithSeq
        }
        return readable.last
    }

    private func latestReadableChannelMessage(for channelID: String) -> MumboChatMessage? {
        Self.latestReadableMessage(in: timelineMessages(for: channelID).filter {
            $0.kind != .systemEvent && $0.kind != .directMessage
        })
    }

    private func latestReadableDirectMessage(for peerIdentity: String) -> MumboChatMessage? {
        Self.latestReadableMessage(in: directMessages(for: peerIdentity).filter {
            $0.kind == .directMessage
                && ($0.senderID == peerIdentity || $0.recipientID == peerIdentity)
        })
    }

    /// Clears local unread state and monotonically schedules `PUT /read-cursor` for the focused
    /// conversation when the window is active and the timeline is pinned to the bottom.
    @discardableResult
    public func reportLatestReadForFocusedConversationIfEligible(
        notifyConversationRead: Bool = true
    ) -> Bool {
        guard isApplicationActive, isConversationSurfaceVisible, isFocusedConversationPinnedToBottom else { return false }
        if let peerIdentity = focusedDirectPeerID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !peerIdentity.isEmpty {
            let hadUnread = unreadTracker.count(forDirectPeer: peerIdentity) > 0
            if hadUnread {
                unreadTracker.clearDirectPeer(peerIdentity)
                syncUnreadCounts()
            }
            if notifyConversationRead || hadUnread {
                onDirectConversationRead?(peerIdentity)
            }
            if let latest = latestReadableDirectMessage(for: peerIdentity),
               let serverID = latest.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !serverID.isEmpty {
                scheduleMarkDirectRead(peerIdentity: peerIdentity, messageID: serverID, seq: latest.seq)
            }
            return true
        }
        if let channelID = focusedChannelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !channelID.isEmpty {
            let hadUnread = unreadTracker.count(forChannel: channelID) > 0
                || unreadTracker.mentionCount(forChannel: channelID) > 0
            if hadUnread {
                unreadTracker.clearChannel(channelID)
                syncUnreadCounts()
            }
            if notifyConversationRead || hadUnread {
                onChannelConversationRead?(channelID)
            }
            if let latest = latestReadableChannelMessage(for: channelID),
               let serverID = latest.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !serverID.isEmpty {
                scheduleMarkChannelRead(channelID: channelID, messageID: serverID, seq: latest.seq)
            }
            return true
        }
        return false
    }

    public func setApplicationActive(_ isActive: Bool) {
        guard isApplicationActive != isActive else { return }
        isApplicationActive = isActive
        if isActive {
            if isConnectedToServer && apiClient != nil {
                startServerLatencyPolling(immediateFirstProbe: true)
            }
            reportLatestReadForFocusedConversationIfEligible()
        } else {
            stopServerLatencyPolling()
        }
    }

    /// Updates whether the conversation timeline surface (channel or DM) is currently visible.
    /// Separate from `isApplicationActive` so hidden compact tabs avoid silent read clearing
    /// without stopping latency polling or outbound typing lifecycle.
    public func setConversationSurfaceVisible(_ isVisible: Bool) {
        guard isConversationSurfaceVisible != isVisible else { return }
        isConversationSurfaceVisible = isVisible
        if isVisible {
            reportLatestReadForFocusedConversationIfEligible()
        }
    }

    public func requestOpenNotificationDestination(_ destination: MumboNotificationDestination) {
        pendingNotificationDestination = destination
    }

    public func consumePendingNotificationDestination() -> MumboNotificationDestination? {
        defer { pendingNotificationDestination = nil }
        return pendingNotificationDestination
    }

    public func setFocusedChannel(_ channelID: String?) {
        if case let .channel(activeID) = activeOutboundTypingTarget, activeID != channelID {
            stopOutboundTyping()
        }
        let didChange = (focusedChannelID != channelID)
        focusedChannelID = channelID
        if didChange && focusedDirectPeerID == nil {
            isFocusedConversationPinnedToBottom = true
        }
        if channelID != nil, focusedDirectPeerID == nil {
            reportLatestReadForFocusedConversationIfEligible()
        }
    }

    public func setFocusedDirectPeer(_ peerIdentity: String?) {
        if case let .direct(activePeer) = activeOutboundTypingTarget, activePeer != peerIdentity {
            stopOutboundTyping()
        }
        let didChange = (focusedDirectPeerID != peerIdentity)
        focusedDirectPeerID = peerIdentity
        if didChange {
            isFocusedConversationPinnedToBottom = true
        }
        if peerIdentity != nil || focusedChannelID != nil {
            reportLatestReadForFocusedConversationIfEligible()
        }
    }

    public func setParticipantIgnored(id: String, ignored: Bool) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != effectiveLocalIdentity else { return }
        let effectiveMuted: Bool
        if let serverKey = currentServerKey {
            preferences.setParticipantIgnored(serverKey: serverKey, identity: trimmed, isIgnored: ignored)
            participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
            ignoredParticipantIDs = preferences.ignoredParticipants(forServerKey: serverKey)
            effectiveMuted = preferences.effectiveParticipantLocalMuted(serverKey: serverKey, identity: trimmed)
        } else {
            var current = participantSocialPreferences[trimmed] ?? .default
            current.isIgnored = ignored
            current.ignoreVoiceUnmuteOverride = false
            updateInMemorySocialPreference(current, identity: trimmed)
            if ignored {
                ignoredParticipantIDs.insert(trimmed)
            } else {
                ignoredParticipantIDs.remove(trimmed)
            }
            effectiveMuted = ignored
        }
        if effectiveMuted {
            locallyMutedParticipantIDs.insert(trimmed)
        } else {
            locallyMutedParticipantIDs.remove(trimmed)
        }
        if ignored {
            pruneTypingParticipant(identity: trimmed)
        }
        Task { [weak self] in
            guard let self else { return }
            await self.voiceTransport.setParticipantLocalMuted(id: trimmed, muted: effectiveMuted)
            self.syncFromTransport()
        }
    }

    /// Injects or updates the in-memory session join token (used for authenticated messaging/attachments).
    /// Restarts the SSE stream via `Authorization: Bearer` header when the token changes while connected.
    /// Never logged or persisted.
    public func setActiveJoinToken(_ token: String?, identity: String? = nil) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        let didChange = (activeJoinToken != normalized)
        activeJoinToken = normalized
        if normalized == nil {
            activeJoinTokenIdentity = nil
        } else if let identity {
            let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
            activeJoinTokenIdentity = trimmedIdentity.isEmpty ? nil : trimmedIdentity
        } else if didChange {
            activeJoinTokenIdentity = nil
        }
        if didChange, supportsAuthenticatedEventStream, let apiClient, activeEventStreamToken != normalized {
            startEventStream(for: apiClient)
        }
    }

    /// Returns authoritative non-self channel reader cursors for `channelID`.
    public func channelReadCursors(for channelID: String) -> [MumboReadCursor] {
        channelReadCursorsByChannel[channelID] ?? []
    }

    /// Returns the DM peer's latest read receipt for `peerIdentity`, if available.
    public func directPeerReceipt(for peerIdentity: String) -> MumboPeerReadReceipt? {
        directPeerReceiptsByPeer[peerIdentity]
    }

    /// Hydrates authoritative reader cursors for `channelID` via `GET /api/v1/channels/{id}/read-cursors`.
    @discardableResult
    public func refreshChannelReadCursors(
        channelID: String,
        expectedSwitchGeneration: UInt64? = nil
    ) async -> Bool {
        guard let apiClient, let token = activeJoinToken else { return false }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response = try await apiClient.listChannelReadCursors(
                channelID: channelID,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            if let expectedSwitchGeneration, channelSwitchGeneration != expectedSwitchGeneration {
                return false
            }
            mergeChannelReadCursors(response.readCursors, for: channelID)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            return false
        }
    }

    /// Hydrates authoritative self & peer DM read cursors via `GET /api/v1/direct-messages/{identity}/read-cursor`.
    @discardableResult
    public func refreshDirectReadCursor(
        peerIdentity: String,
        expectedSwitchGeneration: UInt64? = nil
    ) async -> Bool {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty, let apiClient, let token = activeJoinToken else { return false }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response = try await apiClient.getDirectReadCursor(
                peerIdentity: peer,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            if let expectedSwitchGeneration, channelSwitchGeneration != expectedSwitchGeneration {
                return false
            }
            applyDirectCursorUpdate(
                peerIdentity: peer,
                selfCursor: response.selfCursor,
                peerCursor: response.peerCursor
            )
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            return false
        }
    }

    /// Schedules a debounced, monotonic `PUT /api/v1/channels/{id}/read-cursor` update.
    /// Skips regressions and duplicate reports for the same cursor position.
    public func scheduleMarkChannelRead(
        channelID: String,
        messageID: String,
        seq: UInt64? = nil
    ) {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMsg = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty,
              !trimmedMsg.isEmpty,
              activeJoinToken != nil,
              apiClient != nil else {
            return
        }
        let current = lastReportedChannelCursorByChannel[trimmedChannel]
        guard MumboReadReceiptPolicy.shouldAdvance(
            currentMessageID: current?.id,
            currentSeq: current?.seq,
            candidateMessageID: trimmedMsg,
            candidateSeq: seq
        ) else {
            return
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        let debounce = readCursorDebounceDuration

        let taskID = UUID()
        channelReadReportTasks[trimmedChannel]?.cancel()
        channelReadReportTaskIDs[trimmedChannel] = taskID
        channelReadReportTasks[trimmedChannel] = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled, let self else { return }
            await self.flushChannelReadCursor(
                channelID: trimmedChannel,
                taskID: taskID,
                messageID: trimmedMsg,
                seq: seq,
                expectedScope: expectedScope,
                expectedServerKey: expectedServerKey,
                expectedIdentity: expectedIdentity,
                expectedToken: expectedToken
            )
        }
    }

    private func flushChannelReadCursor(
        channelID: String,
        taskID: UUID,
        messageID: String,
        seq: UInt64?,
        expectedScope: UInt64,
        expectedServerKey: String?,
        expectedIdentity: String?,
        expectedToken: String?
    ) async {
        defer {
            if channelReadReportTaskIDs[channelID] == taskID {
                channelReadReportTaskIDs.removeValue(forKey: channelID)
                channelReadReportTasks.removeValue(forKey: channelID)
            }
        }
        guard sessionScopeGeneration == expectedScope,
              currentServerKey == expectedServerKey,
              effectiveLocalIdentity == expectedIdentity,
              let token = activeJoinToken,
              token == expectedToken,
              let apiClient else {
            return
        }
        let current = lastReportedChannelCursorByChannel[channelID]
        guard MumboReadReceiptPolicy.shouldAdvance(
            currentMessageID: current?.id,
            currentSeq: current?.seq,
            candidateMessageID: messageID,
            candidateSeq: seq
        ) else {
            return
        }
        do {
            let cursor = try await apiClient.setReadCursor(
                channelID: channelID,
                request: SetReadCursorRequest(lastReadMessageID: messageID),
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return
            }
            lastReportedChannelCursorByChannel[channelID] = (
                id: cursor.lastReadMessageID,
                seq: cursor.lastReadSeq ?? seq
            )
            mergeChannelReadCursors([cursor], for: channelID)
            let effectiveUnread = isFocusedChannelEligibleForAutoRead(channelID) ? 0 : cursor.unreadCount
            unreadTracker.setChannelCount(effectiveUnread, for: channelID)
            syncUnreadCounts()
        } catch {
            // Silent fail-safe; next focus/message retries cleanly.
        }
    }

    /// Schedules a debounced, monotonic `PUT /api/v1/direct-messages/{identity}/read-cursor` update.
    /// Never logs DM read cursor payloads or tokens.
    public func scheduleMarkDirectRead(
        peerIdentity: String,
        messageID: String,
        seq: UInt64? = nil
    ) {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMsg = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty,
              !trimmedMsg.isEmpty,
              activeJoinToken != nil,
              apiClient != nil else {
            return
        }
        let current = lastReportedDirectCursorByPeer[peer]
        guard MumboReadReceiptPolicy.shouldAdvance(
            currentMessageID: current?.id,
            currentSeq: current?.seq,
            candidateMessageID: trimmedMsg,
            candidateSeq: seq
        ) else {
            return
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        let debounce = readCursorDebounceDuration

        let taskID = UUID()
        directReadReportTasks[peer]?.cancel()
        directReadReportTaskIDs[peer] = taskID
        directReadReportTasks[peer] = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled, let self else { return }
            await self.flushDirectReadCursor(
                peerIdentity: peer,
                taskID: taskID,
                messageID: trimmedMsg,
                seq: seq,
                expectedScope: expectedScope,
                expectedServerKey: expectedServerKey,
                expectedIdentity: expectedIdentity,
                expectedToken: expectedToken
            )
        }
    }

    private func flushDirectReadCursor(
        peerIdentity: String,
        taskID: UUID,
        messageID: String,
        seq: UInt64?,
        expectedScope: UInt64,
        expectedServerKey: String?,
        expectedIdentity: String?,
        expectedToken: String?
    ) async {
        defer {
            if directReadReportTaskIDs[peerIdentity] == taskID {
                directReadReportTaskIDs.removeValue(forKey: peerIdentity)
                directReadReportTasks.removeValue(forKey: peerIdentity)
            }
        }
        guard sessionScopeGeneration == expectedScope,
              currentServerKey == expectedServerKey,
              effectiveLocalIdentity == expectedIdentity,
              let token = activeJoinToken,
              token == expectedToken,
              let apiClient else {
            return
        }
        let current = lastReportedDirectCursorByPeer[peerIdentity]
        guard MumboReadReceiptPolicy.shouldAdvance(
            currentMessageID: current?.id,
            currentSeq: current?.seq,
            candidateMessageID: messageID,
            candidateSeq: seq
        ) else {
            return
        }
        do {
            let response = try await apiClient.setDirectReadCursor(
                peerIdentity: peerIdentity,
                request: SetReadCursorRequest(lastReadMessageID: messageID),
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return
            }
            lastReportedDirectCursorByPeer[peerIdentity] = (
                id: response.selfCursor.lastReadMessageID,
                seq: response.selfCursor.lastReadSeq ?? seq
            )
            applyDirectCursorUpdate(
                peerIdentity: peerIdentity,
                selfCursor: response.selfCursor,
                peerCursor: response.peerCursor
            )
        } catch {
            // Silent fail-safe; never log DM receipt details.
        }
    }

    private func applyChannelUnreadCounts(from fetchedChannels: [MumboChannel]) {
        var didChange = false
        for channel in fetchedChannels {
            guard let authoritativeUnread = channel.unreadCount else { continue }
            let effectiveUnread = isFocusedChannelEligibleForAutoRead(channel.id) ? 0 : authoritativeUnread
            if unreadTracker.count(forChannel: channel.id) != effectiveUnread {
                unreadTracker.setChannelCount(effectiveUnread, for: channel.id)
                didChange = true
            }
        }
        if didChange {
            syncUnreadCounts()
        }
    }

    private func mergeChannelReadCursors(_ incoming: [MumboReadCursor], for channelID: String) {
        guard !incoming.isEmpty else { return }
        var map = [String: MumboReadCursor]()
        for existing in channelReadCursorsByChannel[channelID] ?? [] {
            let key = existing.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            map[key] = existing
        }
        var didChange = false
        for cursor in incoming {
            let reader = cursor.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reader.isEmpty, !cursor.lastReadMessageID.isEmpty else { continue }
            if let existing = map[reader] {
                let mergedMeta = MumboReadReceiptPolicy.mergedMetadata(
                    existingDisplayName: existing.displayName,
                    existingHasAvatar: existing.hasAvatar,
                    existingAvatarETag: existing.avatarETag,
                    incomingDisplayName: cursor.displayName,
                    incomingHasAvatar: cursor.hasAvatar,
                    incomingAvatarETag: cursor.avatarETag
                )
                let shouldAdvance = MumboReadReceiptPolicy.shouldAdvance(
                    currentMessageID: existing.lastReadMessageID,
                    currentSeq: existing.lastReadSeq,
                    candidateMessageID: cursor.lastReadMessageID,
                    candidateSeq: cursor.lastReadSeq
                )
                if shouldAdvance {
                    let merged = MumboReadCursor(
                        identity: reader,
                        channelID: cursor.channelID,
                        lastReadMessageID: cursor.lastReadMessageID,
                        lastReadSeq: cursor.lastReadSeq ?? existing.lastReadSeq,
                        unreadCount: cursor.unreadCount,
                        updatedAt: MumboReadReceiptPolicy.isNewerTimestamp(cursor.updatedAt, than: existing.updatedAt)
                            ? cursor.updatedAt
                            : existing.updatedAt,
                        displayName: mergedMeta.displayName,
                        hasAvatar: mergedMeta.hasAvatar,
                        avatarETag: mergedMeta.avatarETag
                    )
                    if merged != existing {
                        map[reader] = merged
                        didChange = true
                    }
                } else if cursor.lastReadMessageID == existing.lastReadMessageID {
                    let mergedSeq: UInt64? = {
                        switch (existing.lastReadSeq, cursor.lastReadSeq) {
                        case let (l?, r?): return max(l, r)
                        case let (l?, nil): return l
                        case let (nil, r?): return r
                        case (nil, nil): return nil
                        }
                    }()
                    let mergedUpdatedAt = MumboReadReceiptPolicy.isNewerTimestamp(cursor.updatedAt, than: existing.updatedAt)
                        ? cursor.updatedAt
                        : existing.updatedAt
                    let merged = MumboReadCursor(
                        identity: reader,
                        channelID: existing.channelID,
                        lastReadMessageID: existing.lastReadMessageID,
                        lastReadSeq: mergedSeq,
                        unreadCount: cursor.unreadCount,
                        updatedAt: mergedUpdatedAt,
                        displayName: mergedMeta.displayName,
                        hasAvatar: mergedMeta.hasAvatar,
                        avatarETag: mergedMeta.avatarETag
                    )
                    if merged != existing {
                        map[reader] = merged
                        didChange = true
                    }
                }
            } else {
                map[reader] = cursor
                didChange = true
            }
        }
        if didChange {
            channelReadCursorsByChannel[channelID] = map.values.sorted { lhs, rhs in
                if MumboReadReceiptPolicy.isNewerTimestamp(lhs.updatedAt, than: rhs.updatedAt) {
                    return true
                }
                if MumboReadReceiptPolicy.isNewerTimestamp(rhs.updatedAt, than: lhs.updatedAt) {
                    return false
                }
                return lhs.identity < rhs.identity
            }
        }
        if let localID = effectiveLocalIdentity, let selfCursor = map[localID] {
            let cur = lastReportedChannelCursorByChannel[channelID]
            if MumboReadReceiptPolicy.shouldAdvance(
                currentMessageID: cur?.id,
                currentSeq: cur?.seq,
                candidateMessageID: selfCursor.lastReadMessageID,
                candidateSeq: selfCursor.lastReadSeq
            ) {
                lastReportedChannelCursorByChannel[channelID] = (
                    id: selfCursor.lastReadMessageID,
                    seq: selfCursor.lastReadSeq
                )
            }
        }
    }

    private func applyDirectCursorUpdate(
        peerIdentity: String,
        selfCursor: MumboDirectReadCursor?,
        peerCursor: MumboPeerReadReceipt?
    ) {
        if let selfCursor {
            let existing = directReadCursorsByPeer[peerIdentity]
            let shouldUpdate = existing == nil || MumboReadReceiptPolicy.shouldAdvance(
                currentMessageID: existing?.lastReadMessageID,
                currentSeq: existing?.lastReadSeq,
                candidateMessageID: selfCursor.lastReadMessageID,
                candidateSeq: selfCursor.lastReadSeq
            )
            if shouldUpdate {
                directReadCursorsByPeer[peerIdentity] = selfCursor
                let effectiveUnread = isFocusedDirectPeerEligibleForAutoRead(peerIdentity) ? 0 : selfCursor.unreadCount
                unreadTracker.setDirectPeerCount(effectiveUnread, for: peerIdentity)
                syncUnreadCounts()
            }
            if !selfCursor.lastReadMessageID.isEmpty {
                let cur = lastReportedDirectCursorByPeer[peerIdentity]
                if MumboReadReceiptPolicy.shouldAdvance(
                    currentMessageID: cur?.id,
                    currentSeq: cur?.seq,
                    candidateMessageID: selfCursor.lastReadMessageID,
                    candidateSeq: selfCursor.lastReadSeq
                ) {
                    lastReportedDirectCursorByPeer[peerIdentity] = (
                        id: selfCursor.lastReadMessageID,
                        seq: selfCursor.lastReadSeq
                    )
                }
            }
        }
        if let peerCursor, !peerCursor.lastReadMessageID.isEmpty {
            if let existing = directPeerReceiptsByPeer[peerIdentity] {
                let mergedMeta = MumboReadReceiptPolicy.mergedMetadata(
                    existingDisplayName: existing.displayName,
                    existingHasAvatar: existing.hasAvatar,
                    existingAvatarETag: existing.avatarETag,
                    incomingDisplayName: peerCursor.displayName,
                    incomingHasAvatar: peerCursor.hasAvatar,
                    incomingAvatarETag: peerCursor.avatarETag
                )
                let shouldAdvance = MumboReadReceiptPolicy.shouldAdvance(
                    currentMessageID: existing.lastReadMessageID,
                    currentSeq: existing.lastReadSeq,
                    candidateMessageID: peerCursor.lastReadMessageID,
                    candidateSeq: peerCursor.lastReadSeq
                )
                let mergedUpdatedAt = MumboReadReceiptPolicy.isNewerTimestamp(peerCursor.updatedAt, than: existing.updatedAt)
                    ? peerCursor.updatedAt
                    : existing.updatedAt
                if shouldAdvance {
                    let merged = MumboPeerReadReceipt(
                        identity: peerCursor.identity,
                        lastReadMessageID: peerCursor.lastReadMessageID,
                        lastReadSeq: peerCursor.lastReadSeq ?? existing.lastReadSeq,
                        updatedAt: mergedUpdatedAt,
                        displayName: mergedMeta.displayName,
                        hasAvatar: mergedMeta.hasAvatar,
                        avatarETag: mergedMeta.avatarETag
                    )
                    if merged != existing {
                        directPeerReceiptsByPeer[peerIdentity] = merged
                    }
                } else if peerCursor.lastReadMessageID == existing.lastReadMessageID {
                    let mergedSeq: UInt64? = {
                        switch (existing.lastReadSeq, peerCursor.lastReadSeq) {
                        case let (l?, r?): return max(l, r)
                        case let (l?, nil): return l
                        case let (nil, r?): return r
                        case (nil, nil): return nil
                        }
                    }()
                    let merged = MumboPeerReadReceipt(
                        identity: existing.identity,
                        lastReadMessageID: existing.lastReadMessageID,
                        lastReadSeq: mergedSeq,
                        updatedAt: mergedUpdatedAt,
                        displayName: mergedMeta.displayName,
                        hasAvatar: mergedMeta.hasAvatar,
                        avatarETag: mergedMeta.avatarETag
                    )
                    if merged != existing {
                        directPeerReceiptsByPeer[peerIdentity] = merged
                    }
                }
            } else {
                directPeerReceiptsByPeer[peerIdentity] = peerCursor
            }
        }
    }

    private func syncUnreadCounts() {
        unreadCountsByChannel = unreadTracker.channelCounts
        unreadMentionCountsByChannel = unreadTracker.channelMentionCounts
        directUnreadCountsByPeer = unreadTracker.directPeerCounts
        if !directConversations.isEmpty {
            var changed = false
            let updated = directConversations.map { conv -> MumboDirectConversation in
                let targetUnread = directUnreadCountsByPeer[conv.peerIdentity] ?? 0
                if conv.unreadCount != targetUnread {
                    changed = true
                    return conv.updating(unreadCount: targetUnread)
                }
                return conv
            }
            if changed {
                directConversations = updated
            }
        }
    }

    public func textStreamEvents(for channelID: String) -> [MumboTextMessage] {
        (textStreamEventsByChannel[channelID] ?? []).filter { !shouldSuppressMessage(from: $0.senderID) }
    }

    public func byteStreams(for channelID: String) -> [MumboByteStreamMessage] {
        byteStreamsByChannel[channelID] ?? []
    }

    // MARK: - Local Friends, Ignore-with-Mute Linkage & User Notes

    public func socialPreference(for identity: String) -> ParticipantSocialPreference {
        let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .default }
        return participantSocialPreferences[trimmed] ?? .default
    }

    public func isParticipantFriend(_ identity: String) -> Bool {
        socialPreference(for: identity).isFriend
    }

    public func isParticipantIgnored(_ identity: String) -> Bool {
        let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return socialPreference(for: trimmed).isIgnored || ignoredParticipantIDs.contains(trimmed)
    }

    public func participantNote(for identity: String) -> String? {
        socialPreference(for: identity).note
    }

    public func displayLabel(for identity: String, serverDisplayName: String) -> String {
        socialPreference(for: identity).resolvedDisplayLabel(serverDisplayName: serverDisplayName)
    }

    /// Returns `true` when chat/PM messages from `senderIdentity` should be suppressed locally.
    /// Self messages are never suppressed.
    public func shouldSuppressMessage(from senderIdentity: String) -> Bool {
        let trimmed = senderIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let localIdentity = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localIdentity.isEmpty,
           trimmed == localIdentity {
            return false
        }
        return isParticipantIgnored(trimmed)
    }

    public func filterVisibleChatMessages(_ messages: [MumboChatMessage]) -> [MumboChatMessage] {
        messages.filter { !shouldSuppressMessage(from: $0.senderID) }
    }

    /// Filters control-plane channel, direct (PM), and tree messages, suppressing ignored senders.
    public func filterVisibleMessages(_ messages: [MumboMessage]) -> [MumboMessage] {
        messages.filter { !shouldSuppressMessage(from: $0.senderIdentity) }
    }

    public func setParticipantFriend(id: String, isFriend: Bool) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != effectiveLocalIdentity else { return }
        if let serverKey = currentServerKey {
            preferences.setParticipantFriend(serverKey: serverKey, identity: trimmed, isFriend: isFriend)
            participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
        } else {
            var current = participantSocialPreferences[trimmed] ?? .default
            current.isFriend = isFriend
            updateInMemorySocialPreference(current, identity: trimmed)
        }
    }

    /// Ignores or un-ignores a participant by `(canonicalServerKey, userIdentity)`.
    /// Ignoring suppresses channel/PM messages and defaults to local voice mute;
    /// un-ignoring restores the participant's persisted non-ignore local audio mute state.
    public func setParticipantIgnored(id: String, isIgnored: Bool) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != effectiveLocalIdentity else { return }

        let effectiveMuted: Bool
        if let serverKey = currentServerKey {
            preferences.setParticipantIgnored(serverKey: serverKey, identity: trimmed, isIgnored: isIgnored)
            participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
            ignoredParticipantIDs = preferences.ignoredParticipants(forServerKey: serverKey)
            effectiveMuted = preferences.effectiveParticipantLocalMuted(serverKey: serverKey, identity: trimmed)
        } else {
            var current = participantSocialPreferences[trimmed] ?? .default
            current.isIgnored = isIgnored
            current.ignoreVoiceUnmuteOverride = false
            updateInMemorySocialPreference(current, identity: trimmed)
            if isIgnored {
                ignoredParticipantIDs.insert(trimmed)
            } else {
                ignoredParticipantIDs.remove(trimmed)
            }
            effectiveMuted = isIgnored
        }

        if effectiveMuted {
            locallyMutedParticipantIDs.insert(trimmed)
        } else {
            locallyMutedParticipantIDs.remove(trimmed)
        }
        if isIgnored {
            pruneTypingParticipant(identity: trimmed)
        }
        await voiceTransport.setParticipantLocalMuted(id: trimmed, muted: effectiveMuted)
        syncFromTransport()
    }

    /// Sets or clears a custom local note for `(canonicalServerKey, userIdentity)`.
    /// Clearing the note (`nil` or whitespace-only) reverts the displayed label back to the server display name.
    @discardableResult
    public func setParticipantNote(id: String, note: String?) -> String? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = ParticipantSocialPreference.normalizeNote(note)
        if let serverKey = currentServerKey {
            let stored = preferences.setParticipantNote(serverKey: serverKey, identity: trimmed, note: normalized)
            participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
            return stored
        } else {
            var current = participantSocialPreferences[trimmed] ?? .default
            current.note = normalized
            updateInMemorySocialPreference(current, identity: trimmed)
            return normalized
        }
    }

    private func updateInMemorySocialPreference(_ pref: ParticipantSocialPreference, identity: String) {
        let normalized = ParticipantSocialPreference(
            isFriend: pref.isFriend,
            isIgnored: pref.isIgnored,
            ignoreVoiceUnmuteOverride: pref.ignoreVoiceUnmuteOverride,
            note: pref.note
        )
        if normalized.isDefault {
            participantSocialPreferences.removeValue(forKey: identity)
        } else {
            participantSocialPreferences[identity] = normalized
        }
    }

    public func hasSeenMessage(id: UUID, in channelID: String) -> Bool {
        let key = MumboChatMessage.makeDeduplicationKey(channelID: channelID, messageID: id)
        return seenMessageIDsByChannel[channelID]?.contains(key) ?? false
    }

    public func hasSeenClientMsgID(_ clientMsgID: String, in channelID: String) -> Bool {
        let key = MumboChatMessage.makeClientMsgDeduplicationKey(channelID: channelID, clientMsgID: clientMsgID)
        return seenClientMsgKeysByChannel[channelID]?.contains(key) ?? false
    }

    public func latencyMs(for bookmarkID: UUID) -> Int? {
        latencyStore.latencyMs(for: bookmarkID)
    }

    public func latencyTier(for bookmarkID: UUID) -> MumboLatencyTier {
        latencyStore.latencyTier(for: bookmarkID)
    }

    public func isPingFailed(for bookmarkID: UUID) -> Bool {
        latencyStore.isFailed(for: bookmarkID)
    }

    public func cancelPing(for bookmarkID: UUID) {
        latencyStore.cancel(id: bookmarkID)
    }

    // MARK: - Server Connection & Health

    @discardableResult
    public func pingServer(baseURL: URL) async -> Int? {
        let activeID = activeBookmark?.id
        let urlKey = (try? MumboServerURLNormalizer.canonicalKey(for: baseURL)) ?? baseURL.absoluteString
        let generation = activeID.map { latencyStore.beginPing(for: $0, urlKey: urlKey) }
        let client = apiClientFactory(baseURL)
        do {
            let probe = try await client.probeHealthz()
            let ms = probe.rttMs
            if let activeID, let generation {
                guard latencyStore.completePing(id: activeID, generation: generation, latencyMs: ms, urlKey: urlKey) else {
                    return latencyStore.latencyMs(for: activeID)
                }
            }
            latencyStore.setServerLatencyMs(ms)
            return ms
        } catch {
            if let activeID, let generation {
                guard latencyStore.failPing(id: activeID, generation: generation, urlKey: urlKey) else {
                    return latencyStore.latencyMs(for: activeID)
                }
            }
            latencyStore.setServerLatencyMs(nil)
            return nil
        }
    }

    @discardableResult
    public func pingBookmark(_ bookmark: MumboServerBookmark) async -> Int? {
        let trimmed = bookmark.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            let gen = latencyStore.beginPing(for: bookmark.id, urlKey: trimmed)
            _ = latencyStore.failPing(id: bookmark.id, generation: gen, urlKey: trimmed)
            return nil
        }
        let urlKey = (try? MumboServerURLNormalizer.canonicalKey(for: url)) ?? trimmed
        let generation = latencyStore.beginPing(for: bookmark.id, urlKey: urlKey)
        let client = apiClientFactory(url)
        do {
            let probe = try await client.probeHealthz()
            let ms = probe.rttMs
            let accepted = latencyStore.completePing(id: bookmark.id, generation: generation, latencyMs: ms, urlKey: urlKey)
            if accepted, activeBookmark?.id == bookmark.id {
                latencyStore.setServerLatencyMs(ms)
            }
            return accepted ? ms : latencyStore.latencyMs(for: bookmark.id)
        } catch {
            let accepted = latencyStore.failPing(id: bookmark.id, generation: generation, urlKey: urlKey)
            if accepted, activeBookmark?.id == bookmark.id {
                latencyStore.setServerLatencyMs(nil)
            }
            return nil
        }
    }

    public func pingAllBookmarks() async {
        let snapshot = bookmarks
        await withTaskGroup(of: Void.self) { group in
            for bookmark in snapshot {
                group.addTask { [weak self] in
                    _ = await self?.pingBookmark(bookmark)
                }
            }
        }
    }

    public func pingLatency(baseURL: URL) async -> Int? {
        let client = apiClientFactory(baseURL)
        do {
            return try await client.probeHealthz().rttMs
        } catch {
            return nil
        }
    }

    public nonisolated static let accessTokenRefreshLeewaySeconds: TimeInterval = 60

    nonisolated static func needsAccessTokenRefresh(
        _ session: MumboStoredAuthSession,
        now: Date,
        leewaySeconds: TimeInterval = accessTokenRefreshLeewaySeconds
    ) -> Bool {
        guard let token = session.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return true
        }
        guard let rawExpiry = session.accessExpiresAt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawExpiry.isEmpty,
              let expiry = MumboChatMessage.parseISO8601Date(rawExpiry) else {
            return true
        }
        return expiry.timeIntervalSince(now) <= leewaySeconds
    }

    private static func isRefreshTokenRejectedError(_ error: Error) -> Bool {
        guard case let MumboAPIError.httpError(statusCode, code, _) = error else {
            return false
        }
        if statusCode == 401 || statusCode == 403 {
            return true
        }
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("refresh")
            || normalized.contains("expired")
            || normalized.contains("revoked")
            || normalized == "invalid_credentials"
            || normalized == "unauthorized"
    }

    /// Passively hydrates secret-free identity summaries and remembered-password boolean state
    /// from secure storage with zero auth prompts, zero network requests, and zero audio init.
    public func hydrateSavedIdentities() {
        var candidateURLs: [String] = []
        candidateURLs.reserveCapacity(bookmarks.count + recentServers.count)
        for bookmark in bookmarks {
            candidateURLs.append(bookmark.baseURLString)
        }
        for recent in recentServers {
            candidateURLs.append(recent.baseURLString)
        }
        let result = credentialStore.loadStoredIdentitySummaries(forServerURLs: candidateURLs)
        var lockedFound = !result.lockedServerURLs.isEmpty
        for summary in result.summaries {
            identityCache.store(summary)
        }
        for lockedURL in result.lockedServerURLs {
            identityCache.markCredentialStoreLocked(forServerURL: lockedURL, locked: true)
        }

        var updatedRemembered = Set<String>()
        var seenCanonicals = Set<String>()
        var checkURLs = candidateURLs
        checkURLs.append(contentsOf: result.summaries.map(\.canonicalServerURL))
        for raw in checkURLs {
            guard let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: raw),
                  seenCanonicals.insert(canonical).inserted else {
                continue
            }
            do {
                if try credentialStore.hasAccountPassword(forServerURL: canonical) {
                    updatedRemembered.insert(canonical)
                }
            } catch let error as MumboCredentialStoreError where error.isTransientLock {
                lockedFound = true
            } catch {
                // Passive startup check ignores unreadable entries silently.
            }
        }
        rememberedPasswordServerURLs = updatedRemembered
        if lockedFound {
            isCredentialStoreLocked = true
        }
        if resolvedIdentity == nil, let firstSummary = result.summaries.first {
            resolvedIdentity = firstSummary
        }
    }

    public func connect(
        to bookmark: MumboServerBookmark,
        autoJoinRoot: Bool = true,
        accountPassword: String? = nil,
        rememberPassword: Bool? = nil
    ) async {
        let trimmedURL = bookmark.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            showToast("Invalid server URL: \(bookmark.baseURLString)", type: .error)
            return
        }

        let rawSavedUsername = bookmark.savedUsername?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedIdentity = bookmark.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveIdentityInput: String = {
            if bookmark.authMode == .account {
                let candidate = rawSavedUsername.isEmpty ? trimmedIdentity : rawSavedUsername
                return MumboAccountAuthValidation.normalizedUsername(candidate)
            }
            return trimmedIdentity
        }()
        guard !effectiveIdentityInput.isEmpty else {
            showToast("Username / identity is required.", type: .error)
            return
        }

        let trimmedDisplayName = bookmark.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRememberPassword = bookmark.authMode == .account ? (rememberPassword ?? bookmark.rememberPassword) : false
        let normalizedBookmark = MumboServerBookmark(
            id: bookmark.id,
            name: bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (url.host ?? "Mumbo Server")
                : bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURLString: trimmedURL,
            identity: trimmedIdentity.isEmpty ? effectiveIdentityInput : trimmedIdentity,
            displayName: trimmedDisplayName.isEmpty ? effectiveIdentityInput : trimmedDisplayName,
            authMode: bookmark.authMode,
            savedUsername: bookmark.authMode == .account ? effectiveIdentityInput : nil,
            rememberPassword: resolvedRememberPassword
        )

        connectGeneration &+= 1
        let expectedConnectGen = connectGeneration
        func isConnectStillCurrent() -> Bool {
            connectGeneration == expectedConnectGen
        }

        isLoading = true
        defer {
            if connectGeneration == expectedConnectGen {
                isLoading = false
            }
        }

        let client = apiClientFactory(url)
        let clock = ContinuousClock()
        let start = clock.now
        let startNs = mumboMonotonicNowNs()
        let transport = self.voiceTransport
        let canonicalURL = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: normalizedBookmark.baseURLString)
        let explicitPassword: String? = (accountPassword?.isEmpty == false) ? accountPassword : nil

        // Preserve prior in-memory auth context in case pre-connect auth or handshake fails before switching servers.
        let previousAuthSession = activeAuthSession
        let previousResolvedIdentity = resolvedIdentity
        let previousCredentialStoreLocked = isCredentialStoreLocked
        let previousActiveURL = activeBookmark?.baseURLString
        let previousCanonicalURL = previousActiveURL.flatMap { try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: $0) }
        var didMutateSameServerSession = false
        func restorePreviousAuthContextIfUnchanged() {
            guard isConnectStillCurrent(),
                  activeBookmark?.baseURLString == previousActiveURL,
                  !didMutateSameServerSession else {
                return
            }
            activeAuthSession = previousAuthSession
            resolvedIdentity = previousResolvedIdentity
            isCredentialStoreLocked = previousCredentialStoreLocked
        }

        // Step 1: Restore stored session BEFORE launching speculativeAttempt (fixes late restore / Guest flash).
        var preConnectSession: MumboStoredAuthSession?
        var preConnectLocked = false
        if let canonicalURL {
            if activeAuthSession?.canonicalServerURL == canonicalURL {
                preConnectSession = activeAuthSession
                preConnectLocked = isCredentialStoreLocked
            } else {
                let outcome = restoreSessionForReconnect(serverURL: canonicalURL)
                switch outcome {
                case let .resolved(session, _):
                    preConnectSession = session
                    preConnectLocked = false
                case .deferredKeychainLocked:
                    preConnectSession = nil
                    preConnectLocked = true
                case .preservedCachedIdentity, .none, .failed:
                    preConnectSession = nil
                    preConnectLocked = false
                }
            }
        }

        // Step 2: Pre-connect session refresh (<= 60s), remembered-password re-auth, or Account-mode login.
        if let canonicalURL, !preConnectLocked {
            let expectedAccountUsername = normalizedBookmark.authMode == .account
                ? MumboAccountAuthValidation.normalizedUsername(normalizedBookmark.savedUsername ?? normalizedBookmark.identity)
                : ""
            let sessionUsername = preConnectSession?.user.username.map(MumboAccountAuthValidation.normalizedUsername) ?? ""
            let sessionMatchesAccountMode: Bool = {
                guard let session = preConnectSession, !session.isGuest else { return false }
                if normalizedBookmark.authMode == .account {
                    if explicitPassword != nil {
                        return false
                    }
                    // Fail closed when username is missing or does not match the Account bookmark.
                    guard !expectedAccountUsername.isEmpty,
                          !sessionUsername.isEmpty,
                          sessionUsername == expectedAccountUsername else {
                        return false
                    }
                }
                return true
            }()

            if let existing = preConnectSession, !existing.isGuest, sessionMatchesAccountMode {
                if Self.needsAccessTokenRefresh(existing, now: nowProvider()) {
                    do {
                        let refreshed = try await client.refreshAuthSession(
                            AuthRefreshRequest(refreshToken: existing.refreshToken)
                        )
                        guard isConnectStillCurrent() else { return }
                        let rotated = try MumboStoredAuthSession(
                            serverURL: canonicalURL,
                            response: refreshed,
                            roles: existing.roles
                        )
                        let saveResult = persistAuthSessionWithWarning(rotated)
                        if let err = saveResult.error, err.isTransientLock {
                            preConnectLocked = true
                            preConnectSession = nil
                            showToast(
                                "Waiting for secure storage to unlock before reconnecting.",
                                type: .info,
                                cooldownKey: "credential-store-locked"
                            )
                        } else {
                            preConnectSession = rotated
                            if canonicalURL == previousCanonicalURL {
                                didMutateSameServerSession = true
                            }
                        }
                    } catch {
                        guard isConnectStillCurrent() else { return }
                        if Self.isRefreshTokenRejectedError(error) {
                            let hasOwnerMatch = !sessionUsername.isEmpty
                                && rememberedPasswordOwnerUsername(for: canonicalURL) == sessionUsername
                            let optedInBookmark = hasOwnerMatch && (
                                (normalizedBookmark.rememberPassword && expectedAccountUsername == sessionUsername)
                                || bookmarks.contains { bm in
                                    bm.rememberPassword
                                        && (try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bm.baseURLString)) == canonicalURL
                                        && MumboAccountAuthValidation.normalizedUsername(bm.savedUsername ?? bm.identity) == sessionUsername
                                }
                                || accountPasswordOwners[canonicalURL].map(MumboAccountAuthValidation.normalizedUsername) == sessionUsername
                            )
                            let storedPassword: String? = optedInBookmark
                                ? (try? credentialStore.loadAccountPassword(forServerURL: canonicalURL))
                                : nil
                            if let savedPassword = storedPassword, !savedPassword.isEmpty {
                                do {
                                    let existingDisplay = existing.user.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let safeDisplay = (!existingDisplay.isEmpty && !existingDisplay.hasPrefix("usr_"))
                                        ? existingDisplay
                                        : nil
                                    let reauthed = try await client.createAuthSession(
                                        AuthSessionRequest(
                                            mode: MumboAccountAuthMode.localLogin.rawValue,
                                            displayName: safeDisplay,
                                            username: sessionUsername,
                                            password: savedPassword
                                        )
                                    )
                                    guard isConnectStillCurrent() else { return }
                                    let stored = try MumboStoredAuthSession(
                                        serverURL: canonicalURL,
                                        response: reauthed,
                                        roles: existing.roles
                                    )
                                    let saveResult = persistAuthSessionWithWarning(stored)
                                    if let err = saveResult.error, err.isTransientLock {
                                        preConnectLocked = true
                                        preConnectSession = nil
                                        showToast(
                                            "Waiting for secure storage to unlock before reconnecting.",
                                            type: .info,
                                            cooldownKey: "credential-store-locked"
                                        )
                                    } else {
                                        preConnectSession = stored
                                        directMessageRequiresAccount = false
                                        if canonicalURL == previousCanonicalURL {
                                            didMutateSameServerSession = true
                                        }
                                    }
                                } catch {
                                    guard isConnectStillCurrent() else { return }
                                    restorePreviousAuthContextIfUnchanged()
                                    showToast(MumboAccountAuthErrorMapper.userMessage(for: error), type: .error)
                                    return
                                }
                            } else {
                                restorePreviousAuthContextIfUnchanged()
                                showToast("Your session expired. Please sign in again.", type: .error)
                                return
                            }
                        }
                        // Non-401/403 refresh failures (transient network/offline) preserve the existing in-memory session.
                    }
                }
                if normalizedBookmark.authMode == .account && rememberPassword == false && !preConnectLocked && isConnectStillCurrent() {
                    clearBookmarkRememberPassword(id: normalizedBookmark.id, canonicalURL: canonicalURL, username: expectedAccountUsername)
                }
            } else if normalizedBookmark.authMode == .account {
                let ownerMatches = !expectedAccountUsername.isEmpty
                    && rememberedPasswordOwnerUsername(for: canonicalURL) == expectedAccountUsername
                let savedPassword: String? = (resolvedRememberPassword && ownerMatches)
                    ? (try? credentialStore.loadAccountPassword(forServerURL: canonicalURL))
                    : nil
                guard let passwordToUse = explicitPassword ?? ((savedPassword?.isEmpty == false) ? savedPassword : nil) else {
                    restorePreviousAuthContextIfUnchanged()
                    showToast("Please enter your account password to sign in.", type: .error)
                    return
                }
                do {
                    let optionalDisplay = trimmedDisplayName.isEmpty ? nil : trimmedDisplayName
                    let authResponse = try await client.createAuthSession(
                        AuthSessionRequest(
                            mode: MumboAccountAuthMode.localLogin.rawValue,
                            displayName: optionalDisplay,
                            username: expectedAccountUsername,
                            password: passwordToUse
                        )
                    )
                    guard isConnectStillCurrent() else { return }
                    let stored = try MumboStoredAuthSession(
                        serverURL: canonicalURL,
                        response: authResponse,
                        roles: []
                    )
                    let saveResult = persistAuthSessionWithWarning(stored)
                    if let err = saveResult.error, err.isTransientLock {
                        preConnectLocked = true
                        preConnectSession = nil
                        showToast(
                            "Waiting for secure storage to unlock before reconnecting.",
                            type: .info,
                            cooldownKey: "credential-store-locked"
                        )
                    } else {
                        preConnectSession = stored
                        directMessageRequiresAccount = false
                        if canonicalURL == previousCanonicalURL {
                            didMutateSameServerSession = true
                        }
                    }
                    if resolvedRememberPassword {
                        saveAccountPasswordWithWarning(
                            passwordToUse,
                            forServerURL: canonicalURL,
                            username: authResponse.user.username ?? expectedAccountUsername
                        )
                    } else if rememberPassword == false {
                        clearBookmarkRememberPassword(id: normalizedBookmark.id, canonicalURL: canonicalURL, username: expectedAccountUsername)
                    }
                } catch {
                    guard isConnectStillCurrent() else { return }
                    restorePreviousAuthContextIfUnchanged()
                    showToast(MumboAccountAuthErrorMapper.userMessage(for: error), type: .error)
                    return
                }
            }
        }

        guard isConnectStillCurrent() else { return }

        let speculativeAttempt: SpeculativeJoinTokenAttempt? = {
            guard autoJoinRoot, !preConnectLocked, !isCredentialStoreLocked else { return nil }
            let targetChannelID = sessionRestoreStore
                .load(canonicalServerURL: normalizedBookmark.baseURLString, identity: normalizedBookmark.identity)?
                .channelID ?? "root"
            let speculativeBearer: String? = {
                guard let session = preConnectSession,
                      let token = session.accessToken,
                      !token.isEmpty,
                      let canonicalURL,
                      session.canonicalServerURL == canonicalURL else {
                    return nil
                }
                return token
            }()
            let speculativeDisplayName: String = {
                if let session = preConnectSession, speculativeBearer != nil, !session.isGuest {
                    return MumboResolvedIdentitySummary.resolveDisplayLabel(
                        displayName: session.user.displayName,
                        username: session.user.username,
                        userID: session.user.userID,
                        isGuest: false
                    )
                }
                return MumboResolvedIdentitySummary.resolveDisplayLabel(
                    displayName: normalizedBookmark.displayName,
                    username: normalizedBookmark.savedUsername,
                    userID: normalizedBookmark.identity,
                    isGuest: normalizedBookmark.authMode == .guest
                )
            }()
            let preferredMode = preferences.downlinkAudioMode
            let request = JoinTokenRequest(
                identity: speculativeBearer != nil ? (preConnectSession?.user.userID ?? normalizedBookmark.identity) : normalizedBookmark.identity,
                displayName: speculativeDisplayName,
                password: nil,
                preferredAudioMixMode: preferredMode
            )
            let task = Task<(response: JoinTokenResponse, serverTiming: MumboTokenServerTiming?, elapsedMs: Double)?, Never> {
                try? await client.requestJoinTokenWithTiming(
                    channelID: targetChannelID,
                    request: request,
                    bearerToken: speculativeBearer
                )
            }
            return SpeculativeJoinTokenAttempt(
                channelID: targetChannelID,
                bookmarkBaseURL: normalizedBookmark.baseURLString,
                identity: normalizedBookmark.identity,
                hasBearerToken: speculativeBearer != nil,
                preferredAudioMixMode: preferredMode,
                task: task
            )
        }()

        let infoTask = Task { () throws -> MumboServerInfo in
            let fetched = try await client.fetchServerInfo()
            if let livekitURL = fetched.livekitURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !livekitURL.isEmpty {
                await MainActor.run {
                    transport.prewarmConnection(url: livekitURL)
                }
            }
            return fetched
        }

        do {
            async let channelsTask = client.listChannels()
            async let presenceTask = client.fetchPresence()

            let (info, fetchedChannels, fetchedPresence) = try await (infoTask.value, channelsTask, presenceTask)
            guard isConnectStillCurrent() else {
                infoTask.cancel()
                speculativeAttempt?.task.cancel()
                return
            }
            let elapsed = start.duration(to: clock.now)
            let nowNs = mumboMonotonicNowNs()
            let serverConnectMs = nowNs >= startNs ? Double(nowNs - startNs) / 1_000_000.0 : 0.0
            let connectLatencyMs = max(
                0,
                Int(
                    elapsed.components.seconds * 1000
                        + elapsed.components.attoseconds / 1_000_000_000_000_000
                )
            )

            let previousServerKey = currentServerKey
            let previousIdentity = activeBookmark?.identity
            let nextServerKey = ParticipantAudioPreference.canonicalServerKey(
                serverID: info.serverID,
                baseURLString: normalizedBookmark.baseURLString
            )
            let isSwitchingServerOrIdentity: Bool = {
                guard let previousServerKey else { return false }
                return previousServerKey != nextServerKey || previousIdentity != normalizedBookmark.identity
            }()

            stopServerLatencyPolling()
            if isSwitchingServerOrIdentity {
                latencyStore.reset()
                cancelActiveChannelSwitch()
                await stopLoopback(silent: true)
                guard isConnectStillCurrent() else {
                    infoTask.cancel()
                    speculativeAttempt?.task.cancel()
                    return
                }
            }
            latencyStore.setServerLatencyMs(connectLatencyMs)
            if activeChannelID != nil || connectionState != .disconnected || isSwitchingServerOrIdentity {
                cancelActiveChannelSwitch()
                resetLiveStageSessionState()
                await voiceTransport.disconnect()
                guard isConnectStillCurrent() else {
                    infoTask.cancel()
                    speculativeAttempt?.task.cancel()
                    return
                }
                activeChannelID = nil
            }

            if isSwitchingServerOrIdentity {
                clearServerScopedState()
            }

            stopEventStream()
            apiClient = client
            lastEventID = nil
            lastSeenPublicEventID = 0
            activeBookmark = normalizedBookmark
            serverInfo = info
            channels = fetchedChannels
            applyChannelUnreadCounts(from: fetchedChannels)
            serverParticipants = fetchedPresence
            hasLoadedInitialPresence = true
            syncServerModerationFromPresence()
            channelFilterText = ""
            loadPersistedParticipantSocialPreferences(forServerKey: nextServerKey)
            loadPersistedParticipantAudio(forServerKey: nextServerKey)
            manualSplitParticipantIDs = preferences.manualSplitParticipants(forServerKey: nextServerKey)
            audioMixCoordinator.updateServerCapabilities(supportsServerAudioMix: info.supportsServerAudioMix)
            audioMixCoordinator.setDisconnectedPreferenceState(
                userPreferredMode: preferences.downlinkAudioMode,
                manualSplitIdentities: manualSplitParticipantIDs,
                enabledPluginIdentities: enabledRemotePluginIdentities
            )
            loadPersistedChannelDisplayPreferences(forServerURL: normalizedBookmark.baseURLString)
            ignoredParticipantIDs = preferences.ignoredParticipants(forServerKey: nextServerKey)
            showHiddenChannels = preferences.showHiddenChannels
            restorePersistedAudioIntent(forServerKey: nextServerKey, identity: normalizedBookmark.identity)
            lastClientError = nil
            syncIdentityForConnectedServer(normalizedBookmark)
            syncDuckingConfigToTransport()
            syncPrioritySpeakerOverridesToTransport()
            recordRecentServer(from: normalizedBookmark, serverName: info.name)
            startEventStream(for: client)
            startPresencePolling()
            startServerLatencyPolling()

            if autoJoinRoot {
                ttsAnnouncer.announce(.serverConnected, text: "Connected to \(info.name)")
                await restoreLastChannel(
                    fallbackToRoot: true,
                    speculativeAttempt: speculativeAttempt,
                    serverConnectMs: serverConnectMs
                )
            } else {
                speculativeAttempt?.task.cancel()
                ttsAnnouncer.announce(.serverConnected, text: "Connected to \(info.name)")
                showToast("Connected to \(info.name)", type: .success)
            }
        } catch {
            infoTask.cancel()
            speculativeAttempt?.task.cancel()
            guard isConnectStillCurrent() else {
                return
            }
            restorePreviousAuthContextIfUnchanged()
            let clientError = MumboClientError.from(error)
            lastClientError = clientError
            showToast("Failed to connect: \(clientError.errorDescription ?? error.localizedDescription)", type: .error)
        }
    }

    public func refreshChannelsAndPresence() async {
        await refreshChannelsAndPresence(silent: false, expectedSwitchGeneration: nil)
    }

    private func refreshChannelsAndPresence(
        silent: Bool,
        expectedSwitchGeneration: UInt64? = nil
    ) async {
        guard let apiClient else { return }
        let startEventSeq = eventSequenceApplied
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        do {
            async let channelsTask = apiClient.listChannels(bearerToken: expectedToken)
            async let presenceTask = apiClient.fetchPresence()
            let (fetchedChannels, fetchedPresence) = try await (channelsTask, presenceTask)
            guard self.apiClient?.baseURL == apiClient.baseURL,
                  sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return
            }
            if let expectedSwitchGeneration, expectedSwitchGeneration != channelSwitchGeneration {
                return
            }
            guard !Task.isCancelled else { return }
            guard eventSequenceApplied == startEventSeq else {
                return
            }
            applyChannelUnreadCounts(from: fetchedChannels)
            if channels != fetchedChannels {
                channels = fetchedChannels
            }
            updateServerParticipants(fetchedPresence)
            syncServerModerationFromPresence()
            syncPrioritySpeakerOverridesToTransport()
        } catch {
            if !silent, !Task.isCancelled {
                showToast("Refresh failed: \(error.localizedDescription)", type: .error)
            }
        }
    }

    public func applyRefreshedServerState(
        expectedBaseURL: URL,
        serverInfo: MumboServerInfo,
        channels: [MumboChannel]
    ) {
        guard apiClient?.baseURL == expectedBaseURL else { return }
        self.serverInfo = serverInfo
        self.channels = channels
        if loopbackMode == .server && !isServerLoopbackAvailable {
            let reason = serverLoopbackDisabledReason ?? "Server loopback is no longer available."
            Task { [weak self] in
                await self?.stopLoopback(silent: true)
                self?.loopbackError = reason
            }
        }
    }

    public func applyJoinedChannel(channelID: String) {
        activeChannelID = channelID
    }

    public func disconnectFromServer() async {
        connectGeneration &+= 1
        isLoading = false
        cancelActiveChannelSwitch()
        stopEventStream()
        stopPresencePolling()
        stopServerLatencyPolling()
        latencyStore.reset()
        await stopLoopback(silent: true)
        await voiceTransport.disconnect()
        apiClient = nil
        lastEventID = nil
        lastSeenPublicEventID = 0
        activeBookmark = nil
        serverInfo = nil
        channels = []
        serverParticipants = []
        activeChannelID = nil
        liveParticipants = []
        audioTelemetry.resetAll()
        isLocalInputCaptureActive = false
        isServerMuted = false
        isServerDeafened = false
        connectionState = .disconnected
        controlPlaneState = .disconnected
        mediaPlaneState = .disconnected
        channelFilterText = ""
        clearServerScopedState()
        ttsAnnouncer.announce(.serverDisconnected, text: "Disconnected from server")
        showToast("Disconnected from server", type: .info)
    }

    private func clearServerScopedState() {
        chatMessagesByChannel = [:]
        chatHistoryCursorByChannel = [:]
        chatHistoryHasMoreByChannel = [:]
        isLoadingChatHistoryByChannel = []
        directMessagesByPeer = [:]
        directConversations = []
        directConversationsMutationGeneration = 0
        directHistoryCursorByPeer = [:]
        directHistoryHasMoreByPeer = [:]
        unreadCountsByChannel = [:]
        unreadMentionCountsByChannel = [:]
        directUnreadCountsByPeer = [:]
        channelReadCursorsByChannel = [:]
        directReadCursorsByPeer = [:]
        directPeerReceiptsByPeer = [:]
        lastReportedChannelCursorByChannel = [:]
        lastReportedDirectCursorByPeer = [:]
        for task in channelReadReportTasks.values { task.cancel() }
        channelReadReportTasks = [:]
        channelReadReportTaskIDs = [:]
        for task in directReadReportTasks.values { task.cancel() }
        directReadReportTasks = [:]
        directReadReportTaskIDs = [:]
        clearAllTypingState()
        activeEventStreamToken = nil
        unreadTracker.reset()
        ignoredParticipantIDs = []
        focusedChannelID = nil
        focusedDirectPeerID = nil
        isFocusedConversationPinnedToBottom = true
        isConversationSurfaceVisible = true
        pendingNotificationDestination = nil
        lastSeenPublicEventID = 0
        attachmentsByID = [:]
        attachmentCache.clearAll()
        userProfilesByID = [:]
        avatarVersionsByID = [:]
        avatarCache.clearAll()
        sessionScopeGeneration &+= 1
        hasLoadedInitialPresence = false
        activeJoinToken = nil
        activeJoinTokenIdentity = nil
        directMessageRequiresAccount = false
        textStreamEventsByChannel = [:]
        byteStreamsByChannel = [:]
        byteTransferProgress = []
        seenMessageIDsByChannel = [:]
        seenClientMsgKeysByChannel = [:]
        seenClientMsgKeysByPeer = [:]
        seenTextStreamKeysByChannel = [:]
        participantVolumes = [:]
        locallyMutedParticipantIDs = []
        manualSplitParticipantIDs = []
        knownRemoteParticipantIDsForMix = []
        audioMixCoordinator.setServerSync(nil)
        audioMixCoordinator.handleRoomDisconnected()
        audioMixCoordinator.updateServerCapabilities(supportsServerAudioMix: false)
        participantSocialPreferences = [:]
        pinnedChannelIDs = []
        hiddenChannelIDs = []
        pendingPasswordPrompt = nil
        pendingMovePasswordPrompt = nil
        channelMediaACL = .audioOnly
        isScreenShareEnabled = false
        isCameraEnabled = false
        screenShareCaptureBackend = nil
        remoteVideoTracks = []
        mediaError = nil
        clearSplitStreamSessionState()
        wipeActiveWhipSecret()
        activeWhipSession = nil
        liveStreamsByChannel = [:]
        channelLiveMetaByChannel = [:]
        activeWatchedTrackIDs = []
        focusedStageTrackID = nil
        streamAudioVolumes = [:]
        streamAudioMutedIDs = []
        stageLayoutMode = .hidden
        isGoLiveSheetPresented = false
        whipError = nil
        isWhipOperationInFlight = false
        whipPasswordRequiredChannelID = nil
        isRecording = false
        e2eeStatus = .disabled
        adminSession = nil
        adminBearerToken = nil
        moveTargetParticipant = nil
        adminBans = []
        isLoadingBans = false
        registeredUsers = []
        registeredUsersTotal = 0
        isLoadingRegisteredUsers = false
        rbacRoles = []
        isLoadingRoles = false
        adminMediaNodes = []
        isLoadingMediaNodes = false
        moderationError = nil
        moderatorPrioritySpeakerOverrides = [:]
        voiceTransport.setPrioritySpeakerOverrides([])
    }

    private func loadPersistedParticipantSocialPreferences(forServerKey serverKey: String) {
        participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
    }

    private func loadPersistedChannelDisplayPreferences(forServerURL baseURLString: String) {
        let saved = preferences.channelDisplayPreferences(forServerURL: baseURLString)
        pinnedChannelIDs = Set(saved.pinnedChannelIDs)
        hiddenChannelIDs = Set(saved.hiddenChannelIDs)
    }

    private func loadPersistedParticipantAudio(forServerKey serverKey: String) {
        let saved = preferences.participantAudioPreferences(forServerKey: serverKey)
        var volumes: [String: Double] = [:]
        var muted: Set<String> = []
        for (identity, pref) in saved {
            if abs(pref.volume - ParticipantAudioPreference.defaultVolume) > 0.000_001 {
                volumes[identity] = pref.volume
            }
            if pref.isLocallyMuted {
                muted.insert(identity)
            }
        }
        // Apply ignore-linked default local voice mute while honoring any independent unmute override.
        for (identity, social) in participantSocialPreferences where social.isIgnored {
            if social.ignoreVoiceUnmuteOverride {
                muted.remove(identity)
            } else {
                muted.insert(identity)
            }
        }
        participantVolumes = volumes
        locallyMutedParticipantIDs = muted
    }

    private func replayParticipantAudioToTransport() async {
        for (participantID, volume) in participantVolumes {
            await voiceTransport.setParticipantVolume(id: participantID, volume: volume)
        }
        for participantID in locallyMutedParticipantIDs {
            await voiceTransport.setParticipantLocalMuted(id: participantID, muted: true)
        }
        syncPrioritySpeakerOverridesToTransport()
    }

    // MARK: - Voice Channel Actions

    public static func isPasswordChallengeError(
        statusCode: Int,
        code: String,
        channel: MumboChannel
    ) -> Bool {
        if statusCode == 403 {
            return code == "channel_password_required" || code == "invalid_channel_password"
        }
        if statusCode == 401 {
            return channel.isPasswordProtected
                || code == "channel_password_required"
                || code == "invalid_channel_password"
                || code.localizedCaseInsensitiveContains("password")
        }
        return false
    }

    public func joinChannel(
        _ channel: MumboChannel,
        password: String? = nil,
        isUserInitiated: Bool = true
    ) async {
        await performJoinChannel(channel, password: password, isUserInitiated: isUserInitiated)
    }

    @discardableResult
    public func submitPendingChannelPassword(_ password: String) async -> Bool {
        guard let prompt = pendingPasswordPrompt else { return false }
        return await performJoinChannel(
            prompt.channel,
            password: password,
            isUserInitiated: true
        )
    }

    public func cancelPendingChannelPassword() {
        pendingPasswordPrompt = nil
        pendingMovePasswordPrompt = nil
    }

    public func dismissChannelSwitchFailure() {
        if channelSwitchStore.transition.isFailed {
            channelSwitchStore.reset(keepingGeneration: true)
        }
    }

    private func cancelActiveChannelSwitch() {
        activeSwitchProgressTask?.cancel()
        activeSwitchProgressTask = nil
        activeSwitchTask?.cancel()
        activeSwitchTask = nil
        activeBackgroundRefreshTask?.cancel()
        activeBackgroundRefreshTask = nil
        channelSwitchGeneration &+= 1
        channelSwitchStore.update(
            ChannelSwitchTransition(
                status: .idle,
                generation: channelSwitchGeneration,
                progress: 0.0
            )
        )
    }

    @discardableResult
    private func performJoinChannel(
        _ channel: MumboChannel,
        password: String?,
        isUserInitiated: Bool,
        speculativeAttempt: SpeculativeJoinTokenAttempt? = nil,
        serverConnectMs: Double? = nil
    ) async -> Bool {
        guard let apiClient, let activeBookmark else {
            speculativeAttempt?.task.cancel()
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        if isCredentialStoreLocked {
            speculativeAttempt?.task.cancel()
            showToast(
                "Secure storage is locked — unlock before joining to preserve your identity.",
                type: .info,
                cooldownKey: "credential-store-locked"
            )
            return false
        }

        // Cancel any superseded switch immediately (latest-wins monotonic generation).
        activeSwitchProgressTask?.cancel()
        activeSwitchProgressTask = nil
        activeSwitchTask?.cancel()
        activeBackgroundRefreshTask?.cancel()
        activeBackgroundRefreshTask = nil
        channelSwitchGeneration &+= 1
        let generation = channelSwitchGeneration
        let expectedScope = sessionScopeGeneration
        let sourceChannelID = activeChannelID

        // Emit 0ms optimistic transition state before the first async suspension point.
        // Do not flip coarse `isLoading = true` so subsequent channel clicks can supersede this switch.
        channelSwitchStore.update(
            ChannelSwitchTransition.begin(
                generation: generation,
                sourceChannelID: sourceChannelID,
                targetChannelID: channel.id,
                targetChannelName: channel.name,
                nowUptimeNs: mumboMonotonicNowNs()
            )
        )

        let trimmedPassword: String? = (password?.isEmpty == false) ? password : nil
        let activeBearer: String? = {
            guard let session = activeAuthSession,
                  let token = session.accessToken,
                  !token.isEmpty,
                  let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
                  session.canonicalServerURL == canonical else {
                return nil
            }
            return token
        }()

        let switchTask = Task { @MainActor [weak self] () -> Bool in
            guard let self else {
                speculativeAttempt?.task.cancel()
                return false
            }
            defer {
                if self.channelSwitchGeneration == generation {
                    self.activeSwitchProgressTask?.cancel()
                    self.activeSwitchProgressTask = nil
                    self.activeSwitchTask = nil
                }
            }
            do {
                let tokenResult: (response: JoinTokenResponse, serverTiming: MumboTokenServerTiming?, elapsedMs: Double)
                let requestIdentity: String = {
                    if activeBearer != nil,
                       let userID = self.activeServerScopedAuthSession?.user.userID.trimmingCharacters(in: .whitespacesAndNewlines),
                       !userID.isEmpty {
                        return userID
                    }
                    return activeBookmark.identity
                }()
                let requestDisplayName = self.effectiveLocalDisplayName
                    ?? MumboResolvedIdentitySummary.resolveDisplayLabel(
                        displayName: activeBookmark.displayName,
                        username: activeBookmark.savedUsername,
                        userID: activeBookmark.identity,
                        isGuest: activeBookmark.authMode == .guest
                    )
                let requestedMixMode = self.preferences.downlinkAudioMode
                if trimmedPassword == nil,
                   let attempt = speculativeAttempt,
                   attempt.channelID == channel.id,
                   attempt.bookmarkBaseURL == activeBookmark.baseURLString,
                   attempt.identity == activeBookmark.identity,
                   attempt.hasBearerToken == (activeBearer != nil),
                   attempt.preferredAudioMixMode == requestedMixMode,
                   let speculativeResult = await attempt.task.value,
                   !Task.isCancelled,
                   self.channelSwitchGeneration == generation,
                   self.sessionScopeGeneration == expectedScope,
                   self.activeBookmark?.baseURLString == activeBookmark.baseURLString,
                   self.activeBookmark?.identity == activeBookmark.identity,
                   self.activeServerScopedAuthSession?.accessToken == activeBearer {
                    tokenResult = speculativeResult
                } else {
                    speculativeAttempt?.task.cancel()
                    tokenResult = try await apiClient.requestJoinTokenWithTiming(
                        channelID: channel.id,
                        request: JoinTokenRequest(
                            identity: requestIdentity,
                            displayName: requestDisplayName,
                            password: trimmedPassword,
                            preferredAudioMixMode: requestedMixMode
                        ),
                        bearerToken: activeBearer
                    )
                }
                let tokenResponse = tokenResult.response

                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }

                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.advance(
                        to: .requestingToken,
                        progress: 0.35,
                        generation: generation
                    )
                )

                let targetDeafened = self.isDeafened
                let targetMuted = self.transmitMode == .ptt ? true : (targetDeafened ? true : self.isMuted)

                // Always tear down active or in-flight loopback BEFORE joining a voice channel
                // to prevent dual-producer SPSC ring-buffer races (offline local tap + LiveKit tap)
                // or concurrent public-channel + server-loopback Rooms.
                let hadLoopback = self.loopbackMode.isActive || self.isLoopbackStarting || self.activeLoopbackSessionID != nil
                if hadLoopback {
                    await self.stopLoopback(silent: true)
                    guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                        return false
                    }
                }

                let previousJoinTokenIdentity = self.activeJoinTokenIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
                let nextJoinTokenIdentity = tokenResponse.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                let identityChanged = (previousJoinTokenIdentity != nil && !nextJoinTokenIdentity.isEmpty && previousJoinTokenIdentity != nextJoinTokenIdentity)
                let canUseWarmSwitch: Bool = {
                    guard !hadLoopback, !identityChanged else { return false }
                    switch self.voiceTransport.connectionState {
                    case .connected, .connecting:
                        break
                    case .disconnected, .failed:
                        return false
                    }
                    guard let currentOrigin = self.activeVoiceNodeURL ?? self.voiceTransport.activeVoiceServerURL else {
                        return false
                    }
                    return ChannelSwitchTransition.isSameServerOrigin(currentOrigin, tokenResponse.url)
                }()

                if !canUseWarmSwitch, self.voiceTransport.connectionState != .disconnected {
                    await self.voiceTransport.disconnect()
                    guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                        return false
                    }
                }

                // Replay server-scoped per-user volume/mute before switching so
                // LiveKitVoiceTransport applies them immediately upon room join.
                await self.replayParticipantAudioToTransport()
                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }
                // Configure downlink audio-mix coordinator BEFORE media connect so LiveKitVoiceTransport
                // connects with `autoSubscribe: false` and subscribes strictly according to the mix policy.
                let joinTokenString = tokenResponse.token
                let joinTokenIdentity = tokenResponse.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                self.audioMixCoordinator.setServerSync(
                    MumboAPIAudioMixServerSync(
                        apiClient: apiClient,
                        bearerTokenProvider: { joinTokenString },
                        identityProvider: { joinTokenIdentity.isEmpty ? nil : joinTokenIdentity }
                    )
                )
                let mergedPersistedAudioPrefs = self.currentMergedSpeakerAudioPreferences()
                let persistedManualSplits: Set<String>
                if let serverKey = self.currentServerKey {
                    persistedManualSplits = self.preferences.manualSplitParticipants(forServerKey: serverKey)
                    self.manualSplitParticipantIDs = persistedManualSplits
                } else {
                    persistedManualSplits = self.manualSplitParticipantIDs
                }
                let isChannelE2EE = tokenResponse.isE2EEEnabled
                    || channel.isE2EEEnabled
                    || self.voiceTransport.e2eeConfiguration.enabled
                self.knownRemoteParticipantIDsForMix = []
                _ = self.audioMixCoordinator.configureForChannelJoin(
                    channelID: channel.id,
                    listenerIdentity: joinTokenIdentity.isEmpty ? requestIdentity : joinTokenIdentity,
                    audioMix: tokenResponse.audioMix,
                    isE2EE: isChannelE2EE,
                    serverSupportsAudioMix: self.serverInfo?.supportsServerAudioMix ?? (tokenResponse.audioMix != nil),
                    userPreferredMode: requestedMixMode,
                    persistedManualSplits: persistedManualSplits,
                    persistedAudioPreferences: mergedPersistedAudioPrefs,
                    enabledPluginIdentities: self.enabledRemotePluginIdentities,
                    initialRemoteIdentities: []
                )
                self.voiceTransport.setAudioQualityPreferences(self.preferences.audioQualityPreferences)
                self.voiceTransport.setTransmitMode(self.transmitMode)
                self.voiceTransport.setVADConfiguration(self.preferences.vadConfiguration)
                self.voiceTransport.setInputMicGain(self.preferences.inputMicGain)
                self.voiceTransport.setPostVADAGCEnabled(self.preferences.autoGainControlEnabled)
                if self.transmitMode == .ptt && !self.isMuted {
                    self.isMuted = true
                }
                // Pre-apply target audio intent before connect so redundant post-connect RPCs are skipped.
                self.voiceTransport.prepareAudioIntent(muted: targetMuted, deafened: targetDeafened)
                self.voiceTransport.setJoinContextTiming(
                    serverConnectMs: serverConnectMs,
                    tokenMintMs: tokenResult.elapsedMs,
                    serverTiming: tokenResult.serverTiming
                )

                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.advance(
                        to: .connectingMedia,
                        progress: ChannelSwitchPhase.connectingMedia.defaultProgress,
                        generation: generation
                    )
                )

                // Emit at most a single coarse midpoint advance if the opaque LiveKit room handshake
                // stays in flight, avoiding a high-frequency progress tick storm.
                self.activeSwitchProgressTask?.cancel()
                let progressTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(250))
                    } catch {
                        return
                    }
                    guard let self,
                          !Task.isCancelled,
                          self.channelSwitchGeneration == generation,
                          self.channelSwitchStore.transition.isSwitching else {
                        return
                    }
                    self.channelSwitchStore.update(
                        self.channelSwitchStore.transition.advance(
                            to: .connectingMedia,
                            progress: 0.78,
                            generation: generation
                        )
                    )
                }
                self.activeSwitchProgressTask = progressTask

                // Preserve activeChannelID continuity during warm same-server switches;
                // only clear/assign after connect succeeds (or on rollback if disconnected).
                do {
                    try await self.voiceTransport.switchChannel(
                        using: tokenResponse,
                        preserveAudioSession: canUseWarmSwitch,
                        preserveParticipantAudioSettings: true
                    )
                } catch {
                    progressTask.cancel()
                    if self.channelSwitchGeneration == generation {
                        self.activeSwitchProgressTask = nil
                    }
                    throw error
                }
                progressTask.cancel()
                if self.channelSwitchGeneration == generation {
                    self.activeSwitchProgressTask = nil
                }

                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }

                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.advance(
                        to: .finalizing,
                        progress: 0.95,
                        generation: generation
                    )
                )

                let previousChannelID = self.activeChannelID
                let previousStreamSplit = self.isActiveChannelStreamSplit
                let previousStreamNodeID = self.activeStreamNodeID
                let previousLiveRoomName = self.activeLiveRoomName
                if previousChannelID != channel.id {
                    self.resetLiveStageSessionState()
                }
                let previousJoinToken = self.activeJoinToken
                self.activeChannelID = channel.id
                self.activeJoinToken = tokenResponse.token
                let trimmedTokenIdentity = tokenResponse.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                self.activeJoinTokenIdentity = trimmedTokenIdentity.isEmpty ? nil : trimmedTokenIdentity
                self.activeVoiceNodeURL = tokenResponse.url
                if supportsAuthenticatedEventStream, let client = self.apiClient, previousJoinToken != tokenResponse.token {
                    self.startEventStream(for: client)
                }
                self.voiceTransport.setChannelMediaACL(channel.mediaACL)
                self.syncPrioritySpeakerOverridesToTransport()

                // Coordinate independent secondary Live-Stream room on split channels
                // without ever blocking or disconnecting the primary Voice room.
                if tokenResponse.isStreamSplit {
                    let targetLiveRoom = tokenResponse.effectiveLiveRoomName ?? "mumbo-live-\(channel.id)"
                    let needsReconnect = !previousStreamSplit
                        || previousStreamNodeID != tokenResponse.streamNodeID
                        || previousLiveRoomName != targetLiveRoom
                        || self.voiceTransport.splitStreamState.status != .connected
                    self.isActiveChannelStreamSplit = true
                    self.activeStreamNodeID = tokenResponse.streamNodeID
                    self.activeStreamNodeRegion = tokenResponse.streamNodeRegion
                    self.activeLiveRoomName = targetLiveRoom
                    if needsReconnect {
                        self.scheduleSplitStreamRoomConnect(
                            channelID: channel.id,
                            voiceToken: tokenResponse.token,
                            role: .viewer,
                            expectedSwitchGeneration: generation
                        )
                    }
                } else if previousStreamSplit || self.voiceTransport.isStreamSplitActive {
                    await self.teardownSplitStreamRoom()
                }

                // Coalesce/skip redundant post-connect audio RPC round-trips when already matching.
                if self.voiceTransport.isDeafened != targetDeafened {
                    try await self.voiceTransport.setDeafened(targetDeafened)
                }
                if !targetDeafened && self.voiceTransport.isMuted != targetMuted {
                    try await self.voiceTransport.setMuted(targetMuted)
                }

                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }

                if self.savedIntentDeafened != targetDeafened {
                    self.savedIntentDeafened = targetDeafened
                }
                let nextSavedIntentMuted = targetMuted || targetDeafened
                if self.savedIntentMuted != nextSavedIntentMuted {
                    self.savedIntentMuted = nextSavedIntentMuted
                }
                self.persistRestoreTarget(channelID: channel.id)
                if self.lastClientError != nil {
                    self.lastClientError = nil
                }
                if self.mediaError != nil {
                    self.mediaError = nil
                }
                if self.pendingPasswordPrompt != nil {
                    self.pendingPasswordPrompt = nil
                }
                if !tokenResponse.isE2EEEnabled && !self.voiceTransport.e2eeConfiguration.enabled,
                   self.e2eeStatus != .disabled {
                    self.e2eeStatus = .disabled
                }
                self.syncFromTransport()
                let initialRemoteIDs = Set(
                    self.voiceTransport.participants
                        .filter { !$0.isSelf }
                        .map(\.id)
                )
                self.knownRemoteParticipantIDsForMix = initialRemoteIDs
                self.audioMixCoordinator.hydrateAfterChannelJoin(remoteIdentities: initialRemoteIDs)
                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.complete(generation: generation)
                )

                // Non-blocking, deferred, generation-guarded background refresh so secondary HTTP requests
                // never compete with the first post-join render frame or chat history mount.
                // Capture directConversationsMutationGeneration before sleeping so real-time DM SSE
                // events arriving during the delay window are preserved when GET /direct-messages settles.
                let refreshDelay = self.postJoinBackgroundRefreshDelay
                let scheduledDirectConversationsMutationGen = self.directConversationsMutationGeneration
                self.activeBackgroundRefreshTask?.cancel()
                self.activeBackgroundRefreshTask = Task { @MainActor [weak self] in
                    if refreshDelay > .zero {
                        do {
                            try await Task.sleep(for: refreshDelay)
                        } catch {
                            return
                        }
                    }
                    guard let self,
                          !Task.isCancelled,
                          self.channelSwitchGeneration == generation,
                          self.sessionScopeGeneration == expectedScope,
                          self.isConnectedToServer,
                          self.apiClient != nil else {
                        return
                    }
                    await self.refreshChannelsAndPresence(silent: true, expectedSwitchGeneration: generation)
                    guard !Task.isCancelled,
                          self.channelSwitchGeneration == generation,
                          self.sessionScopeGeneration == expectedScope,
                          self.isConnectedToServer else { return }
                    await self.refreshChannelLiveStreams(channelID: channel.id, expectedSwitchGeneration: generation)
                    guard !Task.isCancelled,
                          self.channelSwitchGeneration == generation,
                          self.sessionScopeGeneration == expectedScope,
                          self.isConnectedToServer else { return }
                    await self.refreshChannelReadCursors(channelID: channel.id, expectedSwitchGeneration: generation)
                    guard !Task.isCancelled,
                          self.channelSwitchGeneration == generation,
                          self.sessionScopeGeneration == expectedScope,
                          self.isConnectedToServer else { return }
                    if let focusedChannel = self.focusedChannelID, focusedChannel != channel.id {
                        await self.refreshChannelReadCursors(channelID: focusedChannel, expectedSwitchGeneration: generation)
                        guard !Task.isCancelled,
                              self.channelSwitchGeneration == generation,
                              self.sessionScopeGeneration == expectedScope,
                              self.isConnectedToServer else { return }
                    }
                    if let focusedPeer = self.focusedDirectPeerID?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !focusedPeer.isEmpty {
                        await self.refreshDirectReadCursor(peerIdentity: focusedPeer, expectedSwitchGeneration: generation)
                        guard !Task.isCancelled,
                              self.channelSwitchGeneration == generation,
                              self.sessionScopeGeneration == expectedScope,
                              self.isConnectedToServer else { return }
                    }
                    _ = await self.refreshDirectConversations(
                        expectedSwitchGeneration: generation,
                        expectedMutationGeneration: scheduledDirectConversationsMutationGen
                    )
                }

                self.ttsAnnouncer.announce(.channelJoined, text: "Joined \(channel.name)")
                self.showToast("Joined \(channel.name)", type: .success)
                return true
            } catch is CancellationError {
                return false
            } catch let MumboAPIError.httpError(statusCode, code, message) where statusCode == 409 && MumboE2EEPolicyError.allConflictCodes.contains(code) {
                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }
                self.pendingPasswordPrompt = nil
                let formatted = self.recordE2EEPolicyConflict(code: code, message: message)
                if case .connected = self.voiceTransport.connectionState {
                    // Keep current room state if voice transport stayed connected.
                } else {
                    self.activeChannelID = nil
                }
                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.fail(
                        message: formatted,
                        generation: generation
                    )
                )
                self.syncFromTransport()
                self.showToast(formatted, type: .error)
                return false
            } catch let MumboAPIError.httpError(statusCode, code, _) where Self.isPasswordChallengeError(statusCode: statusCode, code: code, channel: channel) {
                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }
                if case .connected = self.voiceTransport.connectionState {
                    // Keep current room state if voice transport stayed connected.
                } else {
                    self.activeChannelID = nil
                }
                if isUserInitiated {
                    self.channelSwitchStore.reset(keepingGeneration: true)
                    let isRetry = (password != nil) || (code == "invalid_channel_password")
                    let errorMessage: String? = isRetry
                        ? "Incorrect channel password. Please try again."
                        : nil
                    self.pendingPasswordPrompt = PendingChannelPasswordPrompt(
                        channel: channel,
                        errorMessage: errorMessage,
                        isRetry: isRetry
                    )
                } else {
                    self.channelSwitchStore.update(
                        self.channelSwitchStore.transition.fail(
                            message: "Password required to join \(channel.name).",
                            generation: generation
                        )
                    )
                    self.showToast("Password required to join \(channel.name).", type: .info)
                }
                self.syncFromTransport()
                return false
            } catch {
                guard !Task.isCancelled, self.channelSwitchGeneration == generation else {
                    return false
                }
                self.pendingPasswordPrompt = nil
                let clientError = MumboClientError.from(error)
                self.lastClientError = clientError
                if case .connected = self.voiceTransport.connectionState {
                    // Keep current room state if voice transport stayed connected.
                } else {
                    self.activeChannelID = nil
                }
                let reason = clientError.errorDescription ?? error.localizedDescription
                self.channelSwitchStore.update(
                    self.channelSwitchStore.transition.fail(
                        message: reason,
                        generation: generation
                    )
                )
                self.syncFromTransport()
                self.showToast("Could not join \(channel.name): \(reason)", type: .error)
                return false
            }
        }
        activeSwitchTask = switchTask
        return await switchTask.value
    }

    public func leaveChannel() async {
        cancelActiveChannelSwitch()
        guard activeChannelID != nil || connectionState != .disconnected else { return }
        resetLiveStageSessionState()
        if loopbackMode.isActive {
            await stopLoopback(silent: true)
        }
        await teardownSplitStreamRoom()
        await voiceTransport.disconnect()
        knownRemoteParticipantIDsForMix = []
        audioMixCoordinator.setServerSync(nil)
        audioMixCoordinator.handleRoomDisconnected()
        setActiveJoinToken(nil)
        activeVoiceNodeURL = nil
        activeChannelID = nil
        syncFromTransport()
        await refreshChannelsAndPresence()
        ttsAnnouncer.announce(.channelLeft, text: "Left voice channel")
        showToast("Left voice channel", type: .info)
    }

    // MARK: - Audio Loopback Monitoring (Local & Server)

    /// Transitions audio loopback monitoring to `mode` (`off`, `local`, or `server`).
    /// Modes are strictly mutually exclusive; entering `local` or `server` immediately
    /// pauses normal channel uplink, and leaving `server` deletes the ephemeral server session.
    public func setLoopbackMode(_ mode: MumboLoopbackMode) async {
        if mode == .off {
            await stopLoopback()
            return
        }

        if mode == loopbackMode && (isLoopbackActive || isLoopbackStarting) {
            return
        }

        if mode == .server, let reason = serverLoopbackDisabledReason {
            loopbackError = reason
            showToast(reason, type: .error)
            return
        }

        // Stop any previously active mode cleanly (including DELETE /api/v1/loopback/session/{id}).
        await stopLoopback(silent: true)

        loopbackOperationGeneration &+= 1
        let expectedGeneration = loopbackOperationGeneration
        loopbackError = nil
        isLoopbackStarting = true
        loopbackMode = mode
        isChannelUplinkPausedForLoopback = true
        await voiceTransport.setChannelUplinkPaused(true)
        voiceTransport.setLoopbackGain(loopbackGain)
        voiceTransport.setLoopbackOutputMuted(isLoopbackOutputMuted)

        guard expectedGeneration == loopbackOperationGeneration else {
            return
        }

        switch mode {
        case .off:
            isLoopbackStarting = false
            return

        case .local:
            do {
                try await voiceTransport.startLocalLoopback(
                    gain: loopbackGain,
                    deafened: isLoopbackOutputMuted
                )
                guard expectedGeneration == loopbackOperationGeneration else {
                    await voiceTransport.stopLoopback()
                    return
                }
                isLoopbackStarting = false
                isLoopbackActive = true
                activeLoopbackSessionID = nil
                loopbackAudioProfile = nil
                audioTelemetry.updateLoopbackTelemetry(nil)
                syncFromTransport()
            } catch {
                guard expectedGeneration == loopbackOperationGeneration else { return }
                await rollbackLoopbackAfterError(
                    sessionID: nil,
                    client: apiClient,
                    message: "Local loopback failed: \(Self.sanitizeLoopbackError(error))"
                )
            }

        case .server:
            guard let client = apiClient, let bookmark = activeBookmark else {
                let reason = serverLoopbackDisabledReason ?? "Connect to a Mumbo server to enable Server loopback."
                await rollbackLoopbackAfterError(sessionID: nil, client: nil, message: reason)
                return
            }

            let createdSession: LoopbackSessionResponse
            do {
                createdSession = try await client.createLoopbackSession(
                    LoopbackSessionRequest(
                        identity: bookmark.identity,
                        displayName: bookmark.displayName,
                        channelID: activeChannelID
                    )
                )
            } catch {
                guard expectedGeneration == loopbackOperationGeneration else { return }
                await rollbackLoopbackAfterError(
                    sessionID: nil,
                    client: nil,
                    message: "Server loopback unavailable: \(Self.sanitizeLoopbackError(error))"
                )
                return
            }

            // If cancelled/disconnected/superseded while minting, delete the stale session immediately.
            guard expectedGeneration == loopbackOperationGeneration else {
                try? await client.deleteLoopbackSession(sessionID: createdSession.sessionID)
                return
            }

            // Store ONLY non-secret session metadata (never retain publisher_token / subscriber_token / room_name).
            activeLoopbackSessionID = createdSession.sessionID
            loopbackAudioProfile = createdSession.audioProfile

            do {
                try await voiceTransport.startServerLoopback(
                    session: createdSession,
                    gain: loopbackGain,
                    deafened: isLoopbackOutputMuted
                )
                guard expectedGeneration == loopbackOperationGeneration else {
                    await voiceTransport.stopLoopback()
                    try? await client.deleteLoopbackSession(sessionID: createdSession.sessionID)
                    return
                }
                isLoopbackStarting = false
                isLoopbackActive = true
                audioTelemetry.updateLoopbackTelemetry(voiceTransport.loopbackTelemetry)
                startLoopbackTelemetryPolling()
                syncFromTransport()
            } catch {
                guard expectedGeneration == loopbackOperationGeneration else {
                    try? await client.deleteLoopbackSession(sessionID: createdSession.sessionID)
                    return
                }
                await rollbackLoopbackAfterError(
                    sessionID: createdSession.sessionID,
                    client: client,
                    message: "Server loopback failed: \(Self.sanitizeLoopbackError(error, redacting: [createdSession.publisherToken, createdSession.subscriberToken, createdSession.roomName]))"
                )
            }
        }
    }

    /// Stops any active local or server loopback session, idempotently deletes the ephemeral
    /// server session if present, and resumes normal channel uplink.
    public func stopLoopback(silent: Bool = false) async {
        loopbackOperationGeneration &+= 1
        stopLoopbackTelemetryPolling()

        let sessionIDToDelete = activeLoopbackSessionID
        let clientForDelete = apiClient
        let wasActive = loopbackMode.isActive || isLoopbackActive || isLoopbackStarting || isChannelUplinkPausedForLoopback || sessionIDToDelete != nil

        activeLoopbackSessionID = nil
        loopbackAudioProfile = nil
        audioTelemetry.resetLoopback()
        isLoopbackStarting = false
        isLoopbackActive = false
        loopbackMode = .off
        if !silent {
            loopbackError = nil
        }

        if wasActive {
            await voiceTransport.stopLoopback()
            if isChannelUplinkPausedForLoopback {
                isChannelUplinkPausedForLoopback = false
                await voiceTransport.setChannelUplinkPaused(false)
            }
        }

        if let sessionIDToDelete, !sessionIDToDelete.isEmpty, let clientForDelete {
            try? await clientForDelete.deleteLoopbackSession(sessionID: sessionIDToDelete)
        }
        syncFromTransport()
    }

    /// Updates loopback monitoring playback gain, clamped to `0.0...1.0`.
    public func setLoopbackGain(_ gain: Double) {
        loopbackGain = MumboLoopbackDefaults.clampGain(gain)
    }

    /// Refreshes live SFU round-trip telemetry during Server loopback mode.
    public func refreshLoopbackTelemetry() async {
        guard loopbackMode == .server, isLoopbackActive else { return }
        if let snapshot = await voiceTransport.fetchLoopbackTelemetry() {
            audioTelemetry.updateLoopbackTelemetry(snapshot)
        }
    }

    /// Best-effort silent async teardown invoked on app termination or terminal scene loss.
    public func handleApplicationWillTerminate() async {
        // Synchronously cancel all in-flight tasks, monitors, TTS, and presence delta tracking
        // before the first suspension point so shutdown never emits TTS/toasts or late deltas.
        cancelActiveChannelSwitch()
        clearSplitStreamSessionState()
        toastDismissTask?.cancel()
        toastDismissTask = nil
        stopEventStream()
        stopPresencePolling()
        stopServerLatencyPolling()
        stopLoopbackTelemetryPolling()
        stopNetworkPathMonitoring()
        ttsAnnouncer.stop()
        wipeActiveWhipSecret()
        activeWhipSession = nil
        activeChannelID = nil
        previousTTSChannelID = nil
        previousRemoteLiveParticipantIDs = []
        previousRemoteParticipantNames = [:]

        // Disconnect transport before stopping loopback so an active room never briefly re-enables
        // microphone capture on quit; keep apiClient alive until server loopback cleanup finishes.
        await voiceTransport.disconnect()
        await stopLoopback(silent: true)

        apiClient = nil
        lastEventID = nil
        lastSeenPublicEventID = 0
        activeBookmark = nil
        serverInfo = nil
        channels = []
        serverParticipants = []
        activeChannelID = nil
        liveParticipants = []
        audioTelemetry.resetAll()
        latencyStore.reset()
        isLocalInputCaptureActive = false
        isServerMuted = false
        isServerDeafened = false
        connectionState = .disconnected
        controlPlaneState = .disconnected
        mediaPlaneState = .disconnected
        channelFilterText = ""
        clearServerScopedState()
    }

    private func rollbackLoopbackAfterError(
        sessionID: String?,
        client: MumboAPIClient?,
        message: String
    ) async {
        stopLoopbackTelemetryPolling()
        activeLoopbackSessionID = nil
        loopbackAudioProfile = nil
        audioTelemetry.resetLoopback()
        isLoopbackStarting = false
        isLoopbackActive = false
        loopbackMode = .off
        isChannelUplinkPausedForLoopback = false
        loopbackError = message

        await voiceTransport.stopLoopback()
        await voiceTransport.setChannelUplinkPaused(false)
        if let sessionID, !sessionID.isEmpty, let client {
            try? await client.deleteLoopbackSession(sessionID: sessionID)
        }
        syncFromTransport()
        showToast(message, type: .error)
    }

    private func startLoopbackTelemetryPolling() {
        stopLoopbackTelemetryPolling()
        loopbackTelemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                guard self.loopbackMode == .server, self.isLoopbackActive else { break }
                await self.refreshLoopbackTelemetry()
            }
        }
    }

    private func stopLoopbackTelemetryPolling() {
        loopbackTelemetryTask?.cancel()
        loopbackTelemetryTask = nil
    }

    private static func sanitizeLoopbackError(_ error: Error, redacting secrets: [String] = []) -> String {
        var message = error.localizedDescription
        for secret in secrets where !secret.isEmpty {
            message = message.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        return message
    }

    // MARK: - Channel Management

    /// Login session access token for the connected server, or `nil` when signed out
    /// or when the stored session belongs to a different server.
    private var currentServerSessionToken: String? {
        guard let session = activeAuthSession,
              let token = session.accessToken,
              !token.isEmpty,
              let activeBookmark,
              let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeBookmark.baseURLString),
              session.canonicalServerURL == canonical else {
            return nil
        }
        return token
    }

    public func createChannel(
        parentID: String,
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        temporary: Bool = false,
        password: String? = nil,
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            showToast("Channel name is required.", type: .error)
            return false
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let cleanPassword: String? = (password?.isEmpty == false) ? password : nil
            let created = try await apiClient.createChannel(
                CreateChannelRequest(
                    parentID: parentID,
                    name: trimmedName,
                    description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                    position: max(0, position),
                    maxUsers: max(0, maxUsers),
                    temporary: temporary ? true : nil,
                    password: cleanPassword,
                    voiceNodeID: voiceNodeID,
                    streamNodeID: streamNodeID
                ),
                bearerToken: currentServerSessionToken
            )
            await refreshChannelsAndPresence()
            showToast("Created channel \"\(created.name)\"", type: .success)
            return true
        } catch {
            showToast("Failed to create channel: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    public func updateChannel(
        id: String,
        request: UpdateChannelRequest
    ) async -> Bool {
        guard let apiClient else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        if request.isEmpty {
            return true
        }

        let rootID = serverInfo?.rootChannelID ?? "root"
        if id == rootID {
            if let existingRoot = channels.first(where: { $0.id == rootID }) {
                if let nextName = request.name, nextName != existingRoot.name {
                    showToast(MumboChannelEditValidationError.rootCannotBeRenamed.localizedDescription, type: .error)
                    return false
                }
            } else if request.name != nil {
                showToast(MumboChannelEditValidationError.rootCannotBeRenamed.localizedDescription, type: .error)
                return false
            }
            if request.parentID != nil {
                showToast(MumboChannelEditValidationError.rootCannotBeMoved.localizedDescription, type: .error)
                return false
            }
        }

        if let nextParentID = request.parentID {
            if nextParentID == id || MumboChannelNode.descendantIDs(of: id, in: channels).contains(nextParentID) {
                showToast(MumboChannelEditValidationError.cycleDetected.localizedDescription, type: .error)
                return false
            }
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let updated = try await apiClient.updateChannel(
                id: id,
                request: request,
                bearerToken: currentServerSessionToken
            )
            if let idx = channels.firstIndex(where: { $0.id == updated.id }) {
                channels[idx] = updated
            } else {
                channels.append(updated)
            }
            await refreshChannelsAndPresence(silent: true)
            showToast("Updated channel \"\(updated.name)\"", type: .success)
            return true
        } catch {
            showToast("Failed to update channel: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    public func deleteChannel(id: String) async -> Bool {
        guard let apiClient else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        isLoading = true
        defer { isLoading = false }

        if activeChannelID == id {
            resetLiveStageSessionState()
            await voiceTransport.disconnect()
            activeChannelID = nil
            syncFromTransport()
        }

        do {
            try await apiClient.deleteChannel(id: id, bearerToken: currentServerSessionToken)
            await refreshChannelsAndPresence()
            showToast("Channel deleted", type: .info)
            return true
        } catch {
            showToast("Failed to delete channel: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    // MARK: - Audio Controls & Devices

    public func toggleMute() async {
        let previousMuted = isMuted
        let previousDeafened = isDeafened
        let nextMuted = !isMuted
        if !nextMuted && (isServerMuted || isServerDeafened) {
            showToast(
                isServerDeafened
                    ? "You are deafened by a server moderator and cannot unmute yourself."
                    : "You are muted by a server moderator and cannot unmute yourself.",
                type: .error
            )
            return
        }
        isMuted = nextMuted
        if !nextMuted && isDeafened {
            isDeafened = false
        }
        persistAudioIntent(muted: isMuted, deafened: isDeafened)
        if isLoopbackOutputMuted {
            audioTelemetry.updateLoopbackAudioLevel(0.0)
        }
        await applyAudioStateToTransport(
            previousMuted: previousMuted,
            previousDeafened: previousDeafened
        )
        if isMuted != previousMuted {
            ttsAnnouncer.announce(
                isMuted ? .selfMuted : .selfUnmuted,
                text: isMuted ? "Microphone muted" : "Microphone unmuted"
            )
        }
    }

    public func toggleDeafen() async {
        let previousMuted = isMuted
        let previousDeafened = isDeafened
        let nextDeafened = !isDeafened
        if !nextDeafened && isServerDeafened {
            showToast("You are deafened by a server moderator and cannot undeafen yourself.", type: .error)
            return
        }
        isDeafened = nextDeafened
        if nextDeafened || isServerMuted {
            isMuted = true
        }
        persistAudioIntent(muted: isMuted, deafened: isDeafened)
        if isLoopbackOutputMuted {
            audioTelemetry.updateLoopbackAudioLevel(0.0)
        }
        await applyAudioStateToTransport(
            previousMuted: previousMuted,
            previousDeafened: previousDeafened
        )
        if isDeafened != previousDeafened {
            ttsAnnouncer.announce(
                isDeafened ? .selfDeafened : .selfUndeafened,
                text: isDeafened ? "Audio deafened" : "Audio undeafened"
            )
        }
    }

    public func setPushToTalkTransmitting(_ transmitting: Bool) async {
        guard transmitMode == .ptt else { return }
        if transmitting && (isDeafened || isServerMuted || isServerDeafened) { return }
        let nextMuted = !transmitting
        guard nextMuted != isMuted else { return }
        isMuted = nextMuted
        guard case .connected = voiceTransport.connectionState else { return }
        await voiceTransport.setPushToTalkActive(transmitting)
        syncFromTransport()
    }

    // MARK: - 4-Whitelist Audio Ownership Leases

    public var microphonePermissionStatus: MumboAudioPermissionStatus {
        audioSessionCoordinator.currentPermissionStatus
    }

    public func acquireAudioLease(
        _ lease: MumboAudioOwnershipLease,
        preserveToken: MumboAudioPreserveToken? = nil
    ) throws {
        try audioSessionCoordinator.acquire(lease, preserveToken: preserveToken)
    }

    public func acquireAudioLeaseWithPermissionCheck(
        _ lease: MumboAudioOwnershipLease,
        preserveToken: MumboAudioPreserveToken? = nil
    ) async throws {
        try await audioSessionCoordinator.acquireWithPermissionCheck(lease, preserveToken: preserveToken)
    }

    public func releaseAudioLease(_ lease: MumboAudioOwnershipLease) {
        audioSessionCoordinator.release(lease)
    }

    public func beginVADOnboardingHandoff(
        timeoutSeconds: TimeInterval = MumboAudioSessionCoordinator.defaultPreserveTimeoutSeconds
    ) -> MumboAudioPreserveToken {
        audioSessionCoordinator.beginVADOnboardingHandoff(timeoutSeconds: timeoutSeconds)
    }

    public func cancelVADOnboardingHandoff(_ token: MumboAudioPreserveToken) {
        audioSessionCoordinator.cancelPreserveHandoff(token)
    }

    public func enterVADOnboarding(preserveToken: MumboAudioPreserveToken? = nil) throws {
        try audioSessionCoordinator.enterVADOnboarding(preserveToken: preserveToken)
    }

    public func enterVADOnboardingWithPermissionCheck(preserveToken: MumboAudioPreserveToken? = nil) async throws {
        try await audioSessionCoordinator.acquireWithPermissionCheck(.vadOnboarding, preserveToken: preserveToken)
    }

    public func exitVADOnboarding(unconsumedToken: MumboAudioPreserveToken? = nil) {
        audioSessionCoordinator.exitVADOnboarding(unconsumedToken: unconsumedToken)
    }

    public var selectedInputDeviceChannelCount: Int {
        guard let selectedID = selectedInputDeviceID,
              let device = inputDevices.first(where: { $0.id == selectedID }) else {
            return inputDevices.first(where: \.isDefault)?.channelCount ?? 0
        }
        return device.channelCount
    }

    public func refreshAudioDevices() {
        voiceTransport.refreshAudioDevices()
        syncFromTransport()
    }

    public func selectInputDevice(id: String) async {
        do {
            try await voiceTransport.selectInputDevice(id: id)
            syncFromTransport()
        } catch {
            showToast("Failed to switch microphone: \(error.localizedDescription)", type: .error)
        }
    }

    public func selectOutputDevice(id: String) async {
        do {
            try await voiceTransport.selectOutputDevice(id: id)
            syncFromTransport()
        } catch {
            showToast("Failed to switch speaker: \(error.localizedDescription)", type: .error)
        }
    }

    public func setParticipantVolume(id: String, volume: Double, snapToUnity: Bool = true) async {
        let resolved: Double
        if let serverKey = currentServerKey {
            resolved = preferences.setParticipantVolume(
                serverKey: serverKey,
                identity: id,
                volume: volume,
                snapToUnity: snapToUnity
            )
        } else {
            resolved = snapToUnity
                ? ParticipantAudioPreference.snapVolume(volume)
                : ParticipantAudioPreference.clampVolume(volume)
        }
        if abs(resolved - ParticipantAudioPreference.defaultVolume) <= 0.000_001 {
            participantVolumes.removeValue(forKey: id)
        } else {
            participantVolumes[id] = resolved
        }
        audioMixCoordinator.setSpeakerVolume(identity: id, volume: resolved)
        await voiceTransport.setParticipantVolume(id: id, volume: resolved)
        syncFromTransport()
    }

    public func setParticipantLocalMuted(id: String, muted: Bool) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isParticipantIgnored(trimmed) {
            // Preserve ignore state while recording an independent manual per-user voice mute/unmute override.
            if let serverKey = currentServerKey {
                preferences.setParticipantIgnoreVoiceUnmuteOverride(
                    serverKey: serverKey,
                    identity: trimmed,
                    unmutedOverride: !muted
                )
                if !muted {
                    preferences.setParticipantLocalMuted(serverKey: serverKey, identity: trimmed, muted: false)
                }
                participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
            } else {
                var current = participantSocialPreferences[trimmed] ?? .default
                current.ignoreVoiceUnmuteOverride = !muted
                updateInMemorySocialPreference(current, identity: trimmed)
            }
        } else if let serverKey = currentServerKey {
            preferences.setParticipantLocalMuted(serverKey: serverKey, identity: trimmed, muted: muted)
        }
        if muted {
            locallyMutedParticipantIDs.insert(trimmed)
        } else {
            locallyMutedParticipantIDs.remove(trimmed)
        }
        audioMixCoordinator.setSpeakerMuted(identity: trimmed, muted: muted)
        await voiceTransport.setParticipantLocalMuted(id: trimmed, muted: muted)
        syncFromTransport()
    }

    public func resetParticipantAudio(id: String) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let serverKey = currentServerKey {
            preferences.resetParticipantAudioPreference(serverKey: serverKey, identity: trimmed)
            if isParticipantIgnored(trimmed) {
                preferences.setParticipantIgnoreVoiceUnmuteOverride(
                    serverKey: serverKey,
                    identity: trimmed,
                    unmutedOverride: true
                )
                participantSocialPreferences = preferences.participantSocialPreferences(forServerKey: serverKey)
            }
        } else if isParticipantIgnored(trimmed) {
            var current = participantSocialPreferences[trimmed] ?? .default
            current.ignoreVoiceUnmuteOverride = true
            updateInMemorySocialPreference(current, identity: trimmed)
        }
        participantVolumes.removeValue(forKey: trimmed)
        locallyMutedParticipantIDs.remove(trimmed)
        audioMixCoordinator.resetSpeakerAudio(identity: trimmed)
        await voiceTransport.setParticipantVolume(id: trimmed, volume: ParticipantAudioPreference.defaultVolume)
        await voiceTransport.setParticipantLocalMuted(id: trimmed, muted: false)
        syncFromTransport()
    }

    // MARK: - Downlink Audio Mode, Per-User Split-Out & Plugin Observer Binding (ADR-0009)

    /// Persists the user's preferred downlink audio mode and triggers a live in-room hot-switch
    /// via `PUT /api/v1/channels/{id}/audio-mix/preferences` (zero reconnect or token re-mint).
    public func setDownlinkAudioMode(_ mode: MumboDownlinkAudioMode) {
        if preferences.downlinkAudioMode != mode {
            isSyncingDownlinkModeFromPreferences = true
            preferences.downlinkAudioMode = mode
            isSyncingDownlinkModeFromPreferences = false
        }
        audioMixCoordinator.requestModeSwitch(to: mode)
    }

    /// Persists and applies per-`(serverKey, remoteUserIdentity)` manual split choice (`Independent Track` vs `Server Mix`).
    public func setParticipantManualSplit(id: String, split: Bool) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MumboAudioMixSpeakerPreference.isValidSpeakerKey(trimmed) else { return }
        if let serverKey = currentServerKey {
            preferences.setParticipantManuallySplit(serverKey: serverKey, identity: trimmed, split: split)
            manualSplitParticipantIDs = preferences.manualSplitParticipants(forServerKey: serverKey)
        } else {
            if split {
                manualSplitParticipantIDs.insert(trimmed)
            } else {
                manualSplitParticipantIDs.remove(trimmed)
            }
        }
        audioMixCoordinator.setManualSplit(identity: trimmed, split: split)
    }

    public func isParticipantManuallySplit(_ id: String) -> Bool {
        manualSplitParticipantIDs.contains(id)
    }

    /// Binds a narrow Core-side remote plugin observer (e.g., `AudioPluginRackManager`)
    /// so enabling/removing/bypassing per-user plugins triggers automatic split-out and re-fold
    /// without `MumboCore` importing `MumboUI`.
    public func bindRemotePluginObserver(_ observer: any MumboRemotePluginObserver) {
        remotePluginObserver = observer
        let initial = observer.enabledRemotePluginIdentities
        enabledRemotePluginIdentities = initial
        audioMixCoordinator.setEnabledPluginIdentities(initial)
        observer.onEnabledRemotePluginIdentitiesChange = { [weak self] next in
            guard let self else { return }
            if self.enabledRemotePluginIdentities != next {
                self.enabledRemotePluginIdentities = next
            }
            self.audioMixCoordinator.setEnabledPluginIdentities(next)
        }
    }

    private func currentMergedSpeakerAudioPreferences() -> [String: ParticipantAudioPreference] {
        var result: [String: ParticipantAudioPreference] = [:]
        var allIDs = Set(participantVolumes.keys)
        allIDs.formUnion(locallyMutedParticipantIDs)
        for id in allIDs {
            let vol = participantVolumes[id] ?? ParticipantAudioPreference.defaultVolume
            let muted = locallyMutedParticipantIDs.contains(id)
            let pref = ParticipantAudioPreference(volume: vol, isLocallyMuted: muted)
            if !pref.isDefault {
                result[id] = pref
            }
        }
        return result
    }

    // MARK: - Persistent Chat, Direct Messages, Attachments & Unread State

    /// Loads cursor-paginated channel history from `GET /api/v1/channels/{id}/messages`.
    /// Merges results chronologically and deduplicates against live SSE / Text Stream messages.
    @discardableResult
    public func loadChannelHistory(
        channelID: String,
        loadMore: Bool = false,
        limit: Int = 50
    ) async -> Bool {
        guard let apiClient else { return false }
        guard !isLoadingChatHistoryByChannel.contains(channelID) else { return false }
        if loadMore && chatHistoryHasMoreByChannel[channelID] == false {
            return false
        }
        let cursor = loadMore ? chatHistoryCursorByChannel[channelID] : nil
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        isLoadingChatHistoryByChannel.insert(channelID)
        defer {
            if sessionScopeGeneration == expectedScope,
               currentServerKey == expectedServerKey,
               effectiveLocalIdentity == expectedIdentity {
                isLoadingChatHistoryByChannel.remove(channelID)
            }
        }

        do {
            let response = try await apiClient.listChannelMessages(
                channelID: channelID,
                before: cursor,
                limit: limit,
                bearerToken: expectedToken
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            let chronological = response.messages.reversed().map {
                MumboChatMessage.fromServerMessage($0, defaultChannelID: channelID)
            }
            for item in chronological {
                upsertChannelMessage(item, fromHistory: true)
            }
            if let nextCursor = response.nextCursor, !nextCursor.isEmpty {
                chatHistoryCursorByChannel[channelID] = nextCursor
            } else if !response.hasMore {
                chatHistoryCursorByChannel.removeValue(forKey: channelID)
            }
            chatHistoryHasMoreByChannel[channelID] = response.hasMore
            if let readCursor = response.readCursor {
                let existingSelf = channelReadCursorsByChannel[channelID]?.first(where: { $0.identity == readCursor.identity })
                let isAdvancingOrInitial = existingSelf == nil || MumboReadReceiptPolicy.shouldAdvance(
                    currentMessageID: existingSelf?.lastReadMessageID,
                    currentSeq: existingSelf?.lastReadSeq,
                    candidateMessageID: readCursor.lastReadMessageID,
                    candidateSeq: readCursor.lastReadSeq
                )
                let reportedSelf = lastReportedChannelCursorByChannel[channelID]
                let notBehindLocalReported = reportedSelf == nil || !MumboReadReceiptPolicy.shouldAdvance(
                    currentMessageID: readCursor.lastReadMessageID,
                    currentSeq: readCursor.lastReadSeq,
                    candidateMessageID: reportedSelf?.id ?? "",
                    candidateSeq: reportedSelf?.seq
                )
                mergeChannelReadCursors([readCursor], for: channelID)
                if !isFocusedChannelEligibleForAutoRead(channelID), isAdvancingOrInitial, notBehindLocalReported {
                    unreadTracker.setChannelCount(readCursor.unreadCount, for: channelID)
                    syncUnreadCounts()
                }
            }
            if let readCursors = response.readCursors, !readCursors.isEmpty {
                mergeChannelReadCursors(readCursors, for: channelID)
            }
            if !loadMore, isFocusedChannelEligibleForAutoRead(channelID) {
                reportLatestReadForFocusedConversationIfEligible()
            }
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    public func sendChatMessage(
        _ text: String,
        channelID: String? = nil,
        attachmentIDs: [String] = [],
        format: MumboMessageFormat = .plain,
        mentionIdentities: [String] = [],
        mentionAll: Bool = false,
        replyToID: String? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachmentIDs.isEmpty else { return false }
        let targetChannelID = channelID ?? activeChannelID

        // Preserve offline MockVoiceTransport path when no control-plane join token is active.
        guard let token = activeJoinToken, let apiClient, let targetChannelID else {
            guard case .connected = connectionState, activeChannelID != nil else {
                showToast("Join a voice channel to send chat messages.", type: .error)
                return false
            }
            do {
                try await voiceTransport.sendChatMessage(trimmed)
                return true
            } catch {
                showToast("Message failed: \(error.localizedDescription)", type: .error)
                return false
            }
        }

        let clientUUID = UUID()
        let clientMsgID = clientUUID.uuidString.lowercased()
        let senderID = effectiveLocalIdentity ?? "local"
        let senderName = effectiveLocalDisplayName ?? senderID
        let sanitizedMentions = MumboMentionParser.sanitizeIdentities(mentionIdentities)
        let normalizedReplyToID = (replyToID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        }
        let optimistic = MumboChatMessage(
            id: clientUUID,
            clientMsgID: clientMsgID,
            senderID: senderID,
            senderName: senderName,
            channelID: targetChannelID,
            body: trimmed,
            format: format,
            deliveryState: .sending,
            kind: .channel,
            attachmentIDs: attachmentIDs,
            mentionIdentities: sanitizedMentions,
            mentionAll: mentionAll,
            sentAt: Date(),
            replyToID: normalizedReplyToID
        )
        if activeOutboundTypingTarget == .channel(targetChannelID) {
            stopOutboundTyping()
        }
        upsertChannelMessage(optimistic, fromHistory: false)
        return await dispatchChannelMessage(optimistic, apiClient: apiClient, bearerToken: token)
    }

    /// Retries a previously failed optimistic message reusing the exact same `client_msg_id`
    /// so the control plane handles the retry idempotently.
    @discardableResult
    public func retryChatMessage(clientMsgID: String, in channelID: String) async -> Bool {
        guard let token = activeJoinToken, let apiClient else {
            showToast("Rejoin channel to retry sending.", type: .error)
            return false
        }
        let normalized = clientMsgID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.clientMsgID == normalized }),
              list[idx].deliveryState == .failed else {
            return false
        }
        let retrying = list[idx].withDeliveryState(.sending, failureReason: nil)
        chatMessagesByChannel[channelID]?[idx] = retrying
        return await dispatchChannelMessage(retrying, apiClient: apiClient, bearerToken: token)
    }

    private func dispatchChannelMessage(
        _ optimistic: MumboChatMessage,
        apiClient: MumboAPIClient,
        bearerToken: String
    ) async -> Bool {
        let req = CreateMessageRequest(
            clientMsgID: optimistic.clientMsgID,
            senderIdentity: optimistic.senderID,
            senderDisplayName: optimistic.senderName,
            body: optimistic.body,
            format: optimistic.format,
            replyToID: optimistic.replyToID,
            attachmentIDs: optimistic.attachmentIDs.isEmpty ? nil : optimistic.attachmentIDs,
            mentionIdentities: optimistic.mentionIdentities.isEmpty ? nil : optimistic.mentionIdentities,
            mentionAll: optimistic.mentionAll ? true : nil
        )
        do {
            let response = try await apiClient.sendChannelMessage(
                channelID: optimistic.channelID,
                request: req,
                bearerToken: bearerToken
            )
            let reconciled = MumboChatMessage.fromServerMessage(
                response.message,
                defaultChannelID: optimistic.channelID
            )
            upsertChannelMessage(reconciled, fromHistory: false)
            return true
        } catch let MumboAPIError.httpError(statusCode, code, _)
            where statusCode == 404
                && code != "channel_not_found"
                && optimistic.attachmentIDs.isEmpty
                && activeChannelID == optimistic.channelID {
            // Older server without #216 control-plane messaging: remove the pending
            // HTTP placeholder and fall back cleanly to in-room LiveKit chat.
            removeChannelMessage(clientMsgID: optimistic.clientMsgID, in: optimistic.channelID)
            guard case .connected = connectionState else {
                showToast("Not sent: join channel to send chat messages.", type: .error)
                return false
            }
            do {
                try await voiceTransport.sendChatMessage(optimistic.body)
                return true
            } catch {
                showToast("Message failed: \(error.localizedDescription)", type: .error)
                return false
            }
        } catch {
            markChannelMessageFailed(
                clientMsgID: optimistic.clientMsgID,
                in: optimistic.channelID,
                reason: "Not sent"
            )
            showToast("Not sent: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    private func removeChannelMessage(clientMsgID: String, in channelID: String) {
        let normalized = clientMsgID.lowercased()
        guard var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.clientMsgID == normalized }) else {
            return
        }
        let removed = list.remove(at: idx)
        chatMessagesByChannel[channelID] = list
        let idKey = MumboChatMessage.makeDeduplicationKey(channelID: channelID, messageID: removed.id)
        let clientKey = MumboChatMessage.makeClientMsgDeduplicationKey(channelID: channelID, clientMsgID: normalized)
        seenMessageIDsByChannel[channelID]?.remove(idKey)
        seenClientMsgKeysByChannel[channelID]?.remove(clientKey)
    }

    private func markChannelMessageFailed(clientMsgID: String, in channelID: String, reason: String) {
        let normalized = clientMsgID.lowercased()
        guard var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.clientMsgID == normalized }) else {
            return
        }
        list[idx] = list[idx].withDeliveryState(.failed, failureReason: reason)
        chatMessagesByChannel[channelID] = list
    }

    // MARK: - Message Edit, Delete & Emoji Reactions (#695)

    /// Returns `true` when the local user may delete the given channel message
    /// (either its author or a channel participant with `manage_messages`).
    public func canDeleteChannelMessage(_ message: MumboChatMessage, in channelID: String) -> Bool {
        guard message.kind != .systemEvent,
              message.kind != .directMessage,
              !message.isDeleted,
              message.serverMessageID != nil else {
            return false
        }
        if message.senderID == effectiveLocalIdentity {
            return true
        }
        return channels.first(where: { $0.id == channelID })?.myPermissions?.manageMessages == true
    }

    /// Optimistically edits an authored channel message and rolls back on failure.
    @discardableResult
    public func editChannelMessage(
        messageID: String,
        channelID: String,
        body: String,
        format: MumboMessageFormat? = nil,
        mentionIdentities: [String]? = nil,
        mentionAll: Bool? = nil
    ) async -> Bool {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty,
              let apiClient,
              let token = activeJoinToken,
              var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard !previous.isDeleted,
              previous.senderID == effectiveLocalIdentity else {
            showToast("Only the author can edit this message.", type: .error)
            return false
        }
        let sanitizedMentions = mentionIdentities.map(MumboMentionParser.sanitizeIdentities)
        list[idx] = previous.applyingEdit(
            body: trimmedBody,
            format: format,
            editedAt: Date(),
            mentionIdentities: sanitizedMentions,
            mentionAll: mentionAll
        )
        chatMessagesByChannel[channelID] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let request = UpdateMessageRequest(
            body: trimmedBody,
            format: format,
            mentionIdentities: sanitizedMentions,
            mentionAll: mentionAll
        )
        do {
            let response = try await apiClient.editChannelMessage(
                channelID: channelID,
                messageID: messageID,
                request: request,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            applyUpdatedChannelMessage(response.message, defaultChannelID: channelID)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreChannelMessage(previous, in: channelID)
            showToast("Failed to edit message: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    /// Optimistically tombstones a channel message and rolls back on failure.
    @discardableResult
    public func deleteChannelMessage(
        messageID: String,
        channelID: String
    ) async -> Bool {
        guard let apiClient,
              let token = activeJoinToken,
              var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard canDeleteChannelMessage(previous, in: channelID) else {
            showToast("You do not have permission to delete this message.", type: .error)
            return false
        }
        list[idx] = previous.applyingDeletion(deletedAt: Date())
        chatMessagesByChannel[channelID] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response = try await apiClient.deleteChannelMessage(
                channelID: channelID,
                messageID: messageID,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            applyUpdatedChannelMessage(response.message, defaultChannelID: channelID)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreChannelMessage(previous, in: channelID)
            showToast("Failed to delete message: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    /// Optimistically toggles an emoji reaction on a channel message and rolls back on failure.
    @discardableResult
    public func toggleChannelReaction(
        messageID: String,
        channelID: String,
        emoji: String
    ) async -> Bool {
        let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmoji.isEmpty,
              let apiClient,
              let token = activeJoinToken,
              var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard !previous.isDeleted else { return false }
        let (optimisticReactions, isAdding) = MumboReactionPolicy.applyOptimisticToggle(
            to: previous.reactions,
            emoji: trimmedEmoji
        )
        list[idx] = previous.withReactions(optimisticReactions)
        chatMessagesByChannel[channelID] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response: MessageReactionResponse
            if isAdding {
                response = try await apiClient.addChannelReaction(
                    channelID: channelID,
                    messageID: messageID,
                    emoji: trimmedEmoji,
                    bearerToken: token
                )
            } else {
                response = try await apiClient.removeChannelReaction(
                    channelID: channelID,
                    messageID: messageID,
                    emoji: trimmedEmoji,
                    bearerToken: token
                )
            }
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            if var current = chatMessagesByChannel[channelID],
               let currentIdx = current.firstIndex(where: { $0.serverMessageID == messageID }) {
                current[currentIdx] = current[currentIdx].withReactions(response.reactions)
                chatMessagesByChannel[channelID] = current
            }
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreChannelMessage(previous, in: channelID)
            showToast("Failed to update reaction: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    /// Optimistically edits an authored direct message and rolls back on failure.
    @discardableResult
    public func editDirectMessage(
        peerIdentity: String,
        messageID: String,
        body: String,
        format: MumboMessageFormat? = nil,
        mentionIdentities: [String]? = nil
    ) async -> Bool {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty,
              !trimmedBody.isEmpty,
              let apiClient,
              let token = activeJoinToken,
              var list = directMessagesByPeer[peer],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard !previous.isDeleted,
              previous.senderID == effectiveLocalIdentity else {
            showToast("Only the author can edit this message.", type: .error)
            return false
        }
        let sanitizedMentions = mentionIdentities.map(MumboMentionParser.sanitizeIdentities)
        let optimistic = previous.applyingEdit(
            body: trimmedBody,
            format: format,
            editedAt: Date(),
            mentionIdentities: sanitizedMentions,
            mentionAll: false
        )
        list[idx] = optimistic
        directMessagesByPeer[peer] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let request = UpdateMessageRequest(
            body: trimmedBody,
            format: format,
            mentionIdentities: sanitizedMentions,
            mentionAll: nil
        )
        do {
            let response = try await apiClient.editDirectMessage(
                peerIdentity: peer,
                messageID: messageID,
                request: request,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            applyUpdatedDirectMessage(response.message, peerIdentity: peer)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreDirectMessage(previous, peerIdentity: peer)
            showToast("Failed to edit direct message.", type: .error)
            return false
        }
    }

    /// Optimistically tombstones an authored direct message and rolls back on failure.
    /// Note: `manage_messages` never applies to direct messages.
    @discardableResult
    public func deleteDirectMessage(
        peerIdentity: String,
        messageID: String
    ) async -> Bool {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty,
              let apiClient,
              let token = activeJoinToken,
              var list = directMessagesByPeer[peer],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard !previous.isDeleted,
              previous.senderID == effectiveLocalIdentity else {
            showToast("Only the author can delete this direct message.", type: .error)
            return false
        }
        list[idx] = previous.applyingDeletion(deletedAt: Date())
        directMessagesByPeer[peer] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response = try await apiClient.deleteDirectMessage(
                peerIdentity: peer,
                messageID: messageID,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            applyUpdatedDirectMessage(response.message, peerIdentity: peer)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreDirectMessage(previous, peerIdentity: peer)
            showToast("Failed to delete direct message.", type: .error)
            return false
        }
    }

    /// Optimistically toggles an emoji reaction on a direct message and rolls back on failure.
    @discardableResult
    public func toggleDirectReaction(
        peerIdentity: String,
        messageID: String,
        emoji: String
    ) async -> Bool {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty,
              !trimmedEmoji.isEmpty,
              let apiClient,
              let token = activeJoinToken,
              var list = directMessagesByPeer[peer],
              let idx = list.firstIndex(where: { $0.serverMessageID == messageID }) else {
            return false
        }
        let previous = list[idx]
        guard !previous.isDeleted else { return false }
        let (optimisticReactions, isAdding) = MumboReactionPolicy.applyOptimisticToggle(
            to: previous.reactions,
            emoji: trimmedEmoji
        )
        list[idx] = previous.withReactions(optimisticReactions)
        directMessagesByPeer[peer] = list

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response: MessageReactionResponse
            if isAdding {
                response = try await apiClient.addDirectReaction(
                    peerIdentity: peer,
                    messageID: messageID,
                    emoji: trimmedEmoji,
                    bearerToken: token
                )
            } else {
                response = try await apiClient.removeDirectReaction(
                    peerIdentity: peer,
                    messageID: messageID,
                    emoji: trimmedEmoji,
                    bearerToken: token
                )
            }
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            if var current = directMessagesByPeer[peer],
               let currentIdx = current.firstIndex(where: { $0.serverMessageID == messageID }) {
                current[currentIdx] = current[currentIdx].withReactions(response.reactions)
                directMessagesByPeer[peer] = current
            }
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            restoreDirectMessage(previous, peerIdentity: peer)
            showToast("Failed to update reaction.", type: .error)
            return false
        }
    }

    private func restoreChannelMessage(_ previous: MumboChatMessage, in channelID: String) {
        guard var list = chatMessagesByChannel[channelID],
              let idx = list.firstIndex(where: {
                  $0.id == previous.id
                      || (previous.serverMessageID != nil && $0.serverMessageID == previous.serverMessageID)
              }) else {
            return
        }
        list[idx] = previous
        chatMessagesByChannel[channelID] = list
    }

    private func restoreDirectMessage(_ previous: MumboChatMessage, peerIdentity: String) {
        guard var list = directMessagesByPeer[peerIdentity],
              let idx = list.firstIndex(where: {
                  $0.id == previous.id
                      || (previous.serverMessageID != nil && $0.serverMessageID == previous.serverMessageID)
              }) else {
            return
        }
        list[idx] = previous
        directMessagesByPeer[peerIdentity] = list
    }

    private func applyUpdatedChannelMessage(_ serverMessage: MumboMessage, defaultChannelID: String) {
        let targetChannelID = (serverMessage.channelID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? defaultChannelID
        guard var list = chatMessagesByChannel[targetChannelID],
              let idx = list.firstIndex(where: {
                  $0.serverMessageID == serverMessage.id
                      || $0.clientMsgID == serverMessage.clientMsgID.lowercased()
              }) else {
            return
        }
        let updated = list[idx].reconciled(with: serverMessage)
        guard updated != list[idx] else { return }
        list[idx] = updated
        chatMessagesByChannel[targetChannelID] = list
    }

    private func applyUpdatedDirectMessage(_ serverMessage: MumboMessage, peerIdentity: String) {
        guard var list = directMessagesByPeer[peerIdentity],
              let idx = list.firstIndex(where: {
                  $0.serverMessageID == serverMessage.id
                      || $0.clientMsgID == serverMessage.clientMsgID.lowercased()
              }) else {
            return
        }
        let updated = list[idx].reconciled(with: serverMessage)
        if updated != list[idx] {
            list[idx] = updated
            directMessagesByPeer[peerIdentity] = list
        }
        // Keep the sidebar conversation preview synced if the latest message changed or was deleted.
        if let convIdx = directConversations.firstIndex(where: { $0.peerIdentity == peerIdentity }) {
            let conv = directConversations[convIdx]
            if conv.lastMessageID == serverMessage.id || conv.lastMessageID == serverMessage.clientMsgID.lowercased() {
                let nextPreview = updated.isDeleted
                    ? ""
                    : MumboDirectMessagePolicy.formatPreview(
                        body: updated.body,
                        attachmentCount: updated.attachmentIDs.count
                    )
                var next = directConversations
                next[convIdx] = MumboDirectConversation(
                    peerIdentity: conv.peerIdentity,
                    peerDisplayName: conv.peerDisplayName,
                    peerHasAvatar: conv.peerHasAvatar,
                    peerAvatarETag: conv.peerAvatarETag,
                    lastMessageID: conv.lastMessageID,
                    lastMessageSeq: conv.lastMessageSeq,
                    lastMessagePreview: nextPreview,
                    lastMessageSenderIdentity: conv.lastMessageSenderIdentity,
                    lastMessageAt: conv.lastMessageAt,
                    unreadCount: conv.unreadCount
                )
                directConversationsMutationGeneration &+= 1
                directConversations = next
            }
        }
    }

    private func applyReactionUpdatedEvent(_ event: MumboServerEvent) {
        guard let payload = event.reaction else { return }
        let localID = effectiveLocalIdentity
        if payload.scope == "channel" {
            let channelID = (payload.channelID ?? event.channelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channelID.isEmpty,
                  var list = chatMessagesByChannel[channelID],
                  let idx = list.firstIndex(where: { $0.serverMessageID == payload.messageID }) else {
                return
            }
            guard !list[idx].isDeleted else { return }
            let nextReactions = MumboReactionPolicy.applyingServerEvent(
                to: list[idx].reactions,
                emoji: payload.emoji,
                count: payload.count,
                actor: payload.actor,
                action: payload.action,
                localIdentity: localID
            )
            guard nextReactions != list[idx].reactions else { return }
            list[idx] = list[idx].withReactions(nextReactions)
            chatMessagesByChannel[channelID] = list
        } else if payload.scope == "direct" {
            guard let peer = MumboReactionPolicy.resolveAuthorizedDirectPeer(
                for: payload,
                localIdentity: localID
            ),
            var list = directMessagesByPeer[peer],
            let idx = list.firstIndex(where: { $0.serverMessageID == payload.messageID }) else {
                return
            }
            guard !list[idx].isDeleted else { return }
            let nextReactions = MumboReactionPolicy.applyingServerEvent(
                to: list[idx].reactions,
                emoji: payload.emoji,
                count: payload.count,
                actor: payload.actor,
                action: payload.action,
                localIdentity: localID
            )
            guard nextReactions != list[idx].reactions else { return }
            list[idx] = list[idx].withReactions(nextReactions)
            directMessagesByPeer[peer] = list
        }
    }

    /// Loads the caller's 1:1 direct-message conversation inbox (`GET /api/v1/direct-messages`).
    /// Never logs peer identities, previews, or response payloads.
    @discardableResult
    public func refreshDirectConversations(
        limit: Int = 50,
        expectedSwitchGeneration: UInt64? = nil,
        expectedMutationGeneration: UInt64? = nil
    ) async -> Bool {
        guard let apiClient, let token = activeJoinToken else { return false }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedMutationGen = expectedMutationGeneration ?? directConversationsMutationGeneration
        do {
            let response = try await apiClient.listDirectConversations(
                limit: limit,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            if let expectedSwitchGeneration, channelSwitchGeneration != expectedSwitchGeneration {
                return false
            }
            var mergedByPeer = Dictionary(uniqueKeysWithValues: response.conversations.map { ($0.peerIdentity, $0) })
            let mutatedDuringFetch = (directConversationsMutationGeneration != expectedMutationGen)
            if mutatedDuringFetch {
                // Preserve any newer real-time SSE or optimistic sends received while GET was in flight.
                for local in directConversations {
                    if let remote = mergedByPeer[local.peerIdentity] {
                        let localDate = local.lastMessageDate
                        let remoteDate = remote.lastMessageDate
                        if let localDate, let remoteDate, localDate > remoteDate {
                            mergedByPeer[local.peerIdentity] = local
                        } else if local.lastMessageSeq > remote.lastMessageSeq {
                            mergedByPeer[local.peerIdentity] = local
                        }
                    } else {
                        mergedByPeer[local.peerIdentity] = local
                    }
                }
            }
            let sorted = MumboDirectMessagePolicy.sortConversations(Array(mergedByPeer.values))
            for conv in sorted {
                let effectiveUnread: Int
                if isFocusedDirectPeerEligibleForAutoRead(conv.peerIdentity) || ignoredParticipantIDs.contains(conv.peerIdentity) {
                    effectiveUnread = 0
                } else if mutatedDuringFetch {
                    effectiveUnread = max(conv.unreadCount, unreadTracker.count(forDirectPeer: conv.peerIdentity))
                } else {
                    effectiveUnread = max(0, conv.unreadCount)
                }
                unreadTracker.setDirectPeerCount(effectiveUnread, for: conv.peerIdentity)
            }
            directConversations = sorted.map { conv in
                let effectiveUnread = unreadTracker.count(forDirectPeer: conv.peerIdentity)
                return conv.updating(unreadCount: effectiveUnread)
            }
            syncUnreadCounts()
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            return false
        }
    }

    /// Loads cursor-paginated cross-channel direct message history with `peerIdentity`.
    @discardableResult
    public func loadDirectMessages(
        peerIdentity: String,
        loadMore: Bool = false,
        limit: Int = 50
    ) async -> Bool {
        guard let apiClient, let token = activeJoinToken else { return false }
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty else { return false }
        let cursor = loadMore ? directHistoryCursorByPeer[peer] : nil
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        do {
            let response = try await apiClient.listDirectMessages(
                peerIdentity: peer,
                before: cursor,
                limit: limit,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == token else {
                return false
            }
            let chronological = response.messages.reversed().map {
                MumboChatMessage.fromServerMessage($0, defaultChannelID: activeChannelID ?? "root", recipientName: peer)
            }
            for msg in chronological {
                upsertDirectMessage(msg, peerIdentity: peer, fromHistory: true)
            }
            if let nextCursor = response.nextCursor, !nextCursor.isEmpty {
                directHistoryCursorByPeer[peer] = nextCursor
            } else if !response.hasMore {
                directHistoryCursorByPeer.removeValue(forKey: peer)
            }
            directHistoryHasMoreByPeer[peer] = response.hasMore
            applyDirectCursorUpdate(
                peerIdentity: peer,
                selfCursor: response.selfCursor,
                peerCursor: response.peerCursor
            )
            if !loadMore, isFocusedDirectPeerEligibleForAutoRead(peer) {
                reportLatestReadForFocusedConversationIfEligible()
            }
            return true
        } catch {
            return false
        }
    }

    /// Sends a cross-channel direct message with optimistic rendering and `client_msg_id`
    /// deduplication so server echoes never duplicate the bubble.
    @discardableResult
    public func sendDirectMessage(
        to peerIdentity: String,
        displayName: String? = nil,
        body: String,
        attachmentIDs: [String] = [],
        format: MumboMessageFormat = .plain,
        mentionIdentities: [String] = [],
        replyToID: String? = nil
    ) async -> Bool {
        let trimmedPeer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPeer.isEmpty, (!trimmedBody.isEmpty || !attachmentIDs.isEmpty) else { return false }
        guard let apiClient, let token = activeJoinToken else {
            showToast("Join a channel to send direct messages.", type: .error)
            return false
        }
        let clientUUID = UUID()
        let clientMsgID = clientUUID.uuidString.lowercased()
        let senderID = effectiveLocalIdentity ?? "local"
        let senderName = effectiveLocalDisplayName ?? senderID
        let peerLabel = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? trimmedPeer
        let sanitizedMentions = MumboMentionParser.sanitizeIdentities(mentionIdentities)
        let normalizedReplyToID = (replyToID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        }
        let optimistic = MumboChatMessage(
            id: clientUUID,
            clientMsgID: clientMsgID,
            senderID: senderID,
            senderName: senderName,
            recipientID: trimmedPeer,
            recipientName: peerLabel,
            channelID: activeChannelID ?? "root",
            body: trimmedBody,
            format: format,
            deliveryState: .sending,
            kind: .directMessage,
            attachmentIDs: attachmentIDs,
            mentionIdentities: sanitizedMentions,
            mentionAll: false,
            sentAt: Date(),
            replyToID: normalizedReplyToID
        )
        if activeOutboundTypingTarget == .direct(trimmedPeer) {
            stopOutboundTyping()
        }
        upsertDirectMessage(optimistic, peerIdentity: trimmedPeer, fromHistory: false)
        return await dispatchDirectMessage(optimistic, peerIdentity: trimmedPeer, apiClient: apiClient, bearerToken: token)
    }

    @discardableResult
    public func retryDirectMessage(clientMsgID: String, peerIdentity: String) async -> Bool {
        guard let apiClient, let token = activeJoinToken else { return false }
        let normalized = clientMsgID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let list = directMessagesByPeer[peerIdentity],
              let idx = list.firstIndex(where: { $0.clientMsgID == normalized }),
              list[idx].deliveryState == .failed else {
            return false
        }
        let retrying = list[idx].withDeliveryState(.sending, failureReason: nil)
        directMessagesByPeer[peerIdentity]?[idx] = retrying
        return await dispatchDirectMessage(retrying, peerIdentity: peerIdentity, apiClient: apiClient, bearerToken: token)
    }

    private func dispatchDirectMessage(
        _ optimistic: MumboChatMessage,
        peerIdentity: String,
        apiClient: MumboAPIClient,
        bearerToken: String
    ) async -> Bool {
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let req = CreateMessageRequest(
            clientMsgID: optimistic.clientMsgID,
            senderIdentity: optimistic.senderID,
            senderDisplayName: optimistic.senderName,
            body: optimistic.body,
            format: optimistic.format,
            replyToID: optimistic.replyToID,
            attachmentIDs: optimistic.attachmentIDs.isEmpty ? nil : optimistic.attachmentIDs,
            mentionIdentities: optimistic.mentionIdentities.isEmpty ? nil : optimistic.mentionIdentities,
            mentionAll: nil
        )
        do {
            let response = try await apiClient.sendDirectMessage(
                peerIdentity: peerIdentity,
                request: req,
                bearerToken: bearerToken
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == bearerToken else {
                return false
            }
            let reconciled = MumboChatMessage.fromServerMessage(
                response.message,
                defaultChannelID: optimistic.channelID,
                recipientName: optimistic.recipientName
            )
            upsertDirectMessage(reconciled, peerIdentity: peerIdentity, fromHistory: false)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == bearerToken else {
                return false
            }
            if MumboAccountAuthCopy.isDirectMessageAccountRequiredError(error) {
                directMessageRequiresAccount = true
                if var list = directMessagesByPeer[peerIdentity],
                   let idx = list.firstIndex(where: { $0.clientMsgID == optimistic.clientMsgID }) {
                    list[idx] = list[idx].withDeliveryState(
                        .failed,
                        failureReason: MumboAccountAuthCopy.directMessageFailureReasonSignInRequired
                    )
                    directMessagesByPeer[peerIdentity] = list
                }
                showToast(
                    MumboAccountAuthCopy.directMessagesRequireAccount,
                    type: .error,
                    actionLabel: "Sign In",
                    action: .openAccountAuth
                )
                return false
            }
            if var list = directMessagesByPeer[peerIdentity],
               let idx = list.firstIndex(where: { $0.clientMsgID == optimistic.clientMsgID }) {
                list[idx] = list[idx].withDeliveryState(.failed, failureReason: "Not sent")
                directMessagesByPeer[peerIdentity] = list
            }
            showToast("Direct message could not be sent.", type: .error)
            return false
        }
    }

    /// Returns `true` when the given channel (or the active channel) has E2EE enabled
    /// according to either live channel metadata or the channel directory snapshot.
    public func isChannelE2EEEnabled(channelID: String? = nil) -> Bool {
        guard let targetID = channelID ?? activeChannelID else { return false }
        if channelLiveMetaByChannel[targetID]?.e2eeEnabled == true {
            return true
        }
        if channels.first(where: { $0.id == targetID })?.isE2EEEnabled == true {
            return true
        }
        return false
    }

    /// Uploads a pre-compressed image via the authenticated attachment API (#315).
    /// Fails closed if a plaintext HDR image is targeted at an E2EE-enabled channel.
    /// Uses a full 4-field session-scope guard across the async await boundary.
    public func uploadImageAttachment(
        data: Data,
        mimeType: String,
        filename: String,
        channelID: String? = nil,
        recipientIdentity: String? = nil,
        isHDR: Bool = false
    ) async throws -> MumboAttachment {
        guard let apiClient, let token = activeJoinToken else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel before uploading attachments"
            )
        }
        let resolvedChannelID = recipientIdentity == nil ? (channelID ?? activeChannelID) : nil
        if recipientIdentity == nil,
           isHDR,
           mimeType != "application/octet-stream",
           let resolvedChannelID,
           isChannelE2EEEnabled(channelID: resolvedChannelID) {
            throw MumboAPIError.httpError(
                statusCode: 409,
                code: "e2ee_attachment_plaintext_forbidden",
                message: "Plaintext HDR images cannot be uploaded to end-to-end encrypted channels."
            )
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let attachment = try await apiClient.uploadAttachment(
            data: data,
            mimeType: mimeType,
            filename: filename,
            channelID: resolvedChannelID,
            recipientIdentity: recipientIdentity,
            bearerToken: token
        )
        if sessionScopeGeneration == expectedScope,
           currentServerKey == expectedServerKey,
           effectiveLocalIdentity == expectedIdentity,
           activeJoinToken == token {
            attachmentsByID[attachment.id] = attachment
        }
        return attachment
    }

    /// Uploads a Live Photo companion video via `PUT /api/v1/attachments/{id}/live-video`.
    /// Fails closed when plaintext video targets an E2EE-enabled channel (never falsely
    /// blocking 1:1 DMs sent while viewing an E2EE channel), enforces full 4-field session
    /// scope guards across awaits/catches, and never logs attachment bytes, filenames, or DM peers.
    public func uploadLivePhotoVideo(
        attachmentID: String,
        data: Data,
        mimeType: String,
        channelID: String? = nil,
        recipientIdentity: String? = nil
    ) async throws -> MumboAttachment {
        guard let apiClient, let token = activeJoinToken else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel before uploading attachments"
            )
        }
        let normalizedMIME = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isEncryptedPayload = (normalizedMIME == "application/octet-stream")
        let resolvedChannelID = recipientIdentity == nil ? (channelID ?? activeChannelID) : nil
        if recipientIdentity == nil,
           !isEncryptedPayload,
           let resolvedChannelID,
           isChannelE2EEEnabled(channelID: resolvedChannelID) {
            throw MumboAPIError.httpError(
                statusCode: 409,
                code: "e2ee_attachment_plaintext_forbidden",
                message: "Plaintext Live Photos cannot be uploaded to end-to-end encrypted channels."
            )
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let cacheServerKey = expectedServerKey ?? ""
        let cacheIdentity = expectedIdentity ?? ""
        do {
            let updated = try await apiClient.uploadLivePhotoVideo(
                attachmentID: attachmentID,
                data: data,
                mimeType: normalizedMIME,
                encrypted: isEncryptedPayload ? true : nil,
                bearerToken: token
            )
            if sessionScopeGeneration == expectedScope,
               currentServerKey == expectedServerKey,
               effectiveLocalIdentity == expectedIdentity,
               activeJoinToken == token {
                attachmentsByID[updated.id] = updated
            }
            return updated
        } catch let error as MumboAPIError where error.isAttachmentExpired {
            if sessionScopeGeneration == expectedScope,
               currentServerKey == expectedServerKey,
               effectiveLocalIdentity == expectedIdentity,
               activeJoinToken == token {
                attachmentCache.removeAllVariants(id: attachmentID, serverKey: cacheServerKey, identity: cacheIdentity)
            }
            throw error
        }
    }

    /// Downloads an authenticated attachment (`thumb`, `original`, or `live_video`) using in-memory LRU cache
    /// scoped to `(serverKey, identity)` with ETag revalidation. Fails closed when no session
    /// join token is active, validates full 4-field session scope across awaits/catches,
    /// evicts stale entries on HTTP `410 Gone`, and never logs bearer JWTs.
    public func loadAttachmentData(
        id: String,
        variant: MumboAttachmentVariant = .thumb
    ) async throws -> Data {
        guard let apiClient, let token = activeJoinToken else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to load attachments"
            )
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let serverKey = expectedServerKey ?? ""
        let identity = expectedIdentity ?? ""
        let cached = attachmentCache.get(id: id, variant: variant, serverKey: serverKey, identity: identity)
        let result: MumboAttachmentDownloadResult
        do {
            result = try await apiClient.downloadAttachment(
                id: id,
                variant: variant,
                bearerToken: token,
                ifNoneMatch: cached?.eTag
            )
        } catch let error as MumboAPIError where error.isAttachmentExpired {
            if sessionScopeGeneration == expectedScope,
               currentServerKey == expectedServerKey,
               effectiveLocalIdentity == expectedIdentity,
               activeJoinToken == token {
                attachmentCache.removeAllVariants(id: id, serverKey: serverKey, identity: identity)
            }
            throw error
        }
        switch result {
        case .notModified:
            if let cached { return cached.data }
            throw MumboAPIError.invalidResponse
        case let .data(data, mimeType, eTag):
            if sessionScopeGeneration == expectedScope,
               currentServerKey == expectedServerKey,
               effectiveLocalIdentity == expectedIdentity,
               activeJoinToken == token {
                attachmentCache.set(
                    id: id,
                    variant: variant,
                    data: data,
                    mimeType: mimeType,
                    eTag: eTag,
                    serverKey: serverKey,
                    identity: identity
                )
            }
            return data
        }
    }

    public func cleanupAttachmentPreviews() {
        attachmentCache.cleanupTemporaryPreviews()
    }

    // MARK: - User Profiles, Avatars & Moderator Bio Reset (#327 / #350)

    /// Fetches a user profile from `GET /api/v1/users/{id}/profile`.
    /// Validates `(serverKey, identity, activeJoinToken)` remain unchanged on return so
    /// switching servers or identities mid-flight never poisons cached state.
    public func fetchUserProfile(
        userID: String,
        forceRefresh: Bool = false
    ) async throws -> MumboUserProfile {
        let validatedID = try MumboProfileValidation.validateUserID(userID)
        if !forceRefresh, let existing = userProfilesByID[validatedID] {
            return existing
        }
        guard let apiClient, let token = activeJoinToken else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to load user profiles"
            )
        }
        let serverKey = currentServerKey ?? ""
        let identity = effectiveLocalIdentity ?? ""
        let profile = try await apiClient.fetchUserProfile(userID: validatedID, bearerToken: token)

        guard currentServerKey ?? "" == serverKey,
              effectiveLocalIdentity ?? "" == identity,
              activeJoinToken == token else {
            return profile
        }
        userProfilesByID[validatedID] = profile
        if !profile.hasAvatar {
            avatarCache.invalidate(targetUserID: validatedID, serverKey: serverKey, identity: identity)
            avatarVersionsByID.removeValue(forKey: validatedID)
        } else if let eTag = MumboAvatarCache.formatStrongETag(profile.avatarETag) {
            avatarVersionsByID[validatedID] = eTag
        }
        return profile
    }

    /// Updates the signed-in user's own profile (`display_name` and/or `bio`).
    public func updateSelfProfile(
        displayName: String? = nil,
        bio: String? = nil
    ) async throws -> MumboUserProfile {
        guard let apiClient, let token = activeJoinToken, let selfID = effectiveLocalIdentity, !selfID.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to update your profile"
            )
        }
        let cleanedDisplayName = try displayName.map(MumboProfileValidation.validateDisplayName)
        let cleanedBio = try bio.map(MumboProfileValidation.validateBio)
        guard cleanedDisplayName != nil || cleanedBio != nil else {
            throw MumboProfileValidationError.emptyUpdate
        }
        let serverKey = currentServerKey ?? ""
        let updated = try await apiClient.updateUserProfile(
            userID: selfID,
            request: MumboUpdateUserProfileRequest(displayName: cleanedDisplayName, bio: cleanedBio),
            bearerToken: token
        )
        guard currentServerKey ?? "" == serverKey,
              effectiveLocalIdentity ?? "" == selfID,
              activeJoinToken == token else {
            return updated
        }
        userProfilesByID[selfID] = updated
        showToast("Profile updated", type: .success)
        return updated
    }

    /// Uploads the signed-in user's own avatar and updates the scoped ETag cache.
    public func uploadSelfAvatar(
        data: Data,
        contentType: String
    ) async throws -> MumboAvatarUploadResponse {
        guard let apiClient, let token = activeJoinToken, let selfID = effectiveLocalIdentity, !selfID.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to upload an avatar"
            )
        }
        let safeMIME = try MumboProfileValidation.validateAvatarUpload(data: data, contentType: contentType)
        let serverKey = currentServerKey ?? ""
        let response = try await apiClient.uploadUserAvatar(
            userID: selfID,
            data: data,
            contentType: safeMIME,
            bearerToken: token
        )
        guard currentServerKey ?? "" == serverKey,
              effectiveLocalIdentity ?? "" == selfID,
              activeJoinToken == token else {
            return response
        }
        let formattedETag = MumboAvatarCache.formatStrongETag(response.eTag)
        avatarCache.set(
            targetUserID: selfID,
            data: data,
            mimeType: response.contentType,
            eTag: formattedETag,
            serverKey: serverKey,
            identity: selfID
        )
        if let formattedETag {
            avatarVersionsByID[selfID] = formattedETag
        }
        let existing = userProfilesByID[selfID]
        userProfilesByID[selfID] = MumboUserProfile(
            userID: selfID,
            displayName: existing?.displayName ?? effectiveLocalDisplayName,
            bio: existing?.bio ?? "",
            hasAvatar: true,
            avatarETag: MumboAvatarCache.normalizeETag(response.eTag),
            avatarMIMEType: response.contentType,
            avatarSizeBytes: response.sizeBytes,
            updatedAt: response.updatedAt
        )
        showToast("Avatar updated", type: .success)
        return response
    }

    /// Deletes the signed-in user's own avatar and clears its scoped cache entry.
    public func deleteSelfAvatar() async throws {
        guard let apiClient, let token = activeJoinToken, let selfID = effectiveLocalIdentity, !selfID.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to delete your avatar"
            )
        }
        let serverKey = currentServerKey ?? ""
        try await apiClient.deleteUserAvatar(userID: selfID, bearerToken: token)
        guard currentServerKey ?? "" == serverKey,
              effectiveLocalIdentity ?? "" == selfID,
              activeJoinToken == token else {
            return
        }
        avatarCache.invalidate(targetUserID: selfID, serverKey: serverKey, identity: selfID)
        avatarVersionsByID.removeValue(forKey: selfID)
        if let existing = userProfilesByID[selfID] {
            userProfilesByID[selfID] = MumboUserProfile(
                userID: selfID,
                displayName: existing.displayName,
                bio: existing.bio,
                hasAvatar: false,
                avatarETag: nil,
                avatarMIMEType: nil,
                avatarSizeBytes: nil,
                updatedAt: existing.updatedAt
            )
        }
        showToast("Avatar removed", type: .info)
    }

    /// Loads a user's avatar bytes using the `(serverKey, identity, targetUserID)`-scoped
    /// memory + disk ETag cache. Returns `nil` if the user has no avatar (HTTP 404).
    public func loadUserAvatarData(
        userID: String,
        knownETag: String? = nil
    ) async throws -> Data? {
        let validatedID = try MumboProfileValidation.validateUserID(userID)
        guard let apiClient, let token = activeJoinToken else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "join a channel to load avatars"
            )
        }
        let serverKey = currentServerKey ?? ""
        let identity = effectiveLocalIdentity ?? ""
        let cached = avatarCache.get(targetUserID: validatedID, serverKey: serverKey, identity: identity)
        if let cached,
           let knownETag,
           MumboAvatarCache.etagsMatch(cached.eTag, knownETag) {
            return cached.data
        }
        do {
            let result = try await apiClient.downloadUserAvatar(
                userID: validatedID,
                bearerToken: token,
                ifNoneMatch: cached?.eTag
            )
            switch result {
            case .notModified:
                guard currentServerKey ?? "" == serverKey,
                      effectiveLocalIdentity ?? "" == identity,
                      activeJoinToken == token else {
                    return nil
                }
                if let cached { return cached.data }
                throw MumboAPIError.invalidResponse
            case let .data(data, mimeType, eTag):
                guard currentServerKey ?? "" == serverKey,
                      effectiveLocalIdentity ?? "" == identity,
                      activeJoinToken == token else {
                    return nil
                }
                let formattedETag = MumboAvatarCache.formatStrongETag(eTag)
                avatarCache.set(
                    targetUserID: validatedID,
                    data: data,
                    mimeType: mimeType,
                    eTag: formattedETag,
                    serverKey: serverKey,
                    identity: identity
                )
                if let formattedETag {
                    avatarVersionsByID[validatedID] = formattedETag
                }
                return data
            }
        } catch let MumboAPIError.httpError(statusCode, _, _) where statusCode == 404 {
            if currentServerKey ?? "" == serverKey,
               effectiveLocalIdentity ?? "" == identity,
               activeJoinToken == token {
                avatarCache.invalidate(targetUserID: validatedID, serverKey: serverKey, identity: identity)
                avatarVersionsByID.removeValue(forKey: validatedID)
            }
            return nil
        }
    }

    /// Moderator/admin reset of a target user's bio. Requires an explicit in-memory
    /// moderator/admin bearer token and never modifies the caller's own profile unless
    /// `userID` explicitly matches the caller.
    public func resetUserBioAsModerator(
        userID: String,
        reason: String? = nil,
        adminBearerToken: String
    ) async throws -> MumboAdminResetUserBioResponse {
        let validatedID = try MumboProfileValidation.validateUserID(userID)
        guard let apiClient else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "connect to a server before moderating user profiles"
            )
        }
        let serverKey = currentServerKey ?? ""
        let identity = effectiveLocalIdentity ?? ""
        let response = try await apiClient.adminResetUserBio(
            userID: validatedID,
            reason: reason,
            adminBearerToken: adminBearerToken
        )
        if currentServerKey ?? "" == serverKey,
           effectiveLocalIdentity ?? "" == identity {
            userProfilesByID[validatedID] = response.profile
        }
        showToast("Reset bio for \(validatedID)", type: .info)
        return response
    }

    // MARK: - E2EE Controls (Redacted State, Zero Secret Retention)

    @discardableResult
    public func configureE2EE(
        _ configuration: MumboE2EEConfiguration,
        initialKey: MumboE2EEKeyMaterial? = nil
    ) async -> Bool {
        do {
            try await voiceTransport.configureE2EE(configuration, initialKey: initialKey)
            syncE2EEFromTransport(clearErrorOnActive: true)
            if !configuration.enabled {
                e2eeStatus = .disabled
            } else if voiceTransport.e2eeState == .active || voiceTransport.e2eeState == .disabled {
                // Clear prior error when a new valid configuration is accepted.
                let config = voiceTransport.e2eeConfiguration
                e2eeStatus = MumboE2EEStatus(
                    enabled: config.enabled,
                    state: voiceTransport.e2eeState,
                    mode: config.mode,
                    kdf: config.keyDerivationAlgorithm,
                    keyIndex: voiceTransport.e2eeKeyIndex,
                    epoch: voiceTransport.e2eeEpoch,
                    epochID: voiceTransport.e2eeEpochID,
                    forwardSecrecyFingerprint: voiceTransport.e2eeForwardSecrecyFingerprint,
                    peerCount: voiceTransport.e2eePeerCount,
                    lastRotationReason: voiceTransport.e2eeLastRotationReason,
                    errorCode: nil,
                    error: nil
                )
            }
            showToast(configuration.enabled ? "E2EE configured (\(configuration.mode.rawValue))" : "E2EE disabled", type: .success)
            return true
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("E2EE configuration failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    /// Configures SFrame E2EE from a transient passphrase (PBKDF2) or raw key bytes (HKDF).
    /// Zeroizes transient byte copies before returning and never stores secret material.
    @discardableResult
    public func configureE2EE(
        mode: E2EEMode,
        passphraseOrKeyData: Data?,
        keyIndex: Int32 = 0,
        keySize: MumboE2EEKeySize = .bits256,
        sharedKeyMode: Bool = true
    ) async -> Bool {
        guard mode != .none else {
            await clearE2EEKeys()
            return true
        }
        let config = MumboE2EEConfiguration.forMode(mode, keySize: keySize, sharedKeyMode: sharedKeyMode)
        guard let rawInput = passphraseOrKeyData, !rawInput.isEmpty else {
            return await configureE2EE(config, initialKey: nil)
        }
        var keyBytes = [UInt8](rawInput)
        defer { MumboE2EEKeyMaterial.secureZero(&keyBytes) }

        let requiredBytes = config.minimumKeyByteCount
        guard keyBytes.count >= requiredBytes else {
            let reason = (config.keyDerivationAlgorithm == .pbkdf2)
                ? "Passphrase must be at least \(requiredBytes) UTF-8 bytes."
                : "Raw HKDF key must be at least \(requiredBytes) bytes."
            setE2EEError(code: "invalid_key_length", message: reason)
            showToast(reason, type: .error)
            return false
        }
        do {
            let material = try MumboE2EEKeyMaterial(
                keyBytes: keyBytes,
                keyIndex: keyIndex,
                epoch: 0,
                mode: config.mode,
                keyRingSize: config.keyRingSize
            )
            return await configureE2EE(config, initialKey: material)
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("E2EE configuration failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func rotateE2EEKey(keyData: Data, keyIndex: Int32? = nil) async -> Bool {
        var mutableData = keyData
        defer { MumboE2EEKeyMaterial.secureZero(&mutableData) }
        let config = voiceTransport.e2eeConfiguration.normalized()
        if config.enabled {
            let requiredBytes = config.minimumKeyByteCount
            guard mutableData.count >= requiredBytes else {
                let reason = (config.keyDerivationAlgorithm == .pbkdf2)
                    ? "Passphrase must be at least \(requiredBytes) UTF-8 bytes."
                    : "Raw HKDF key must be at least \(requiredBytes) bytes."
                setE2EEError(code: "invalid_key_length", message: reason)
                showToast(reason, type: .error)
                return false
            }
        }
        do {
            _ = try await voiceTransport.rotateE2EEKey(keyData: mutableData, keyIndex: keyIndex)
            syncE2EEFromTransport(clearErrorOnActive: true)
            showToast("E2EE key rotated (index \(voiceTransport.e2eeKeyIndex))", type: .success)
            return true
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("E2EE key rotation failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func ratchetE2EEKey(participantIdentity: String? = nil, keyIndex: Int32? = nil) async -> Bool {
        do {
            _ = try await voiceTransport.ratchetE2EEKey(participantIdentity: participantIdentity, keyIndex: keyIndex)
            syncE2EEFromTransport(clearErrorOnActive: true)
            showToast("E2EE key ratcheted (epoch \(voiceTransport.e2eeEpoch))", type: .success)
            return true
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("E2EE key ratchet failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    public func clearE2EEKeys() async {
        await voiceTransport.clearE2EEKeys()
        e2eeStatus = .disabled
        showToast("E2EE keys cleared", type: .info)
    }

    /// Starts an automated Forward-Secrecy (`sframe_ratchet`) session with a freshly
    /// generated in-memory 256-bit CSPRNG epoch key (never persisted to disk).
    @discardableResult
    public func enableForwardSecrecyEpoch(
        keySize: MumboE2EEKeySize = .bits256,
        epochTTLSeconds: TimeInterval = MumboE2EEConfiguration.defaultEpochTTLSeconds
    ) async -> Bool {
        let config = MumboE2EEConfiguration.forMode(
            .sframeRatchet,
            keySize: keySize,
            sharedKeyMode: true,
            epochTTLSeconds: epochTTLSeconds
        )
        do {
            let initialKey = try MumboE2EEKeyMaterial.generate(
                byteCount: keySize.byteCount,
                keyIndex: 0,
                epoch: 1,
                mode: .sframeRatchet,
                keyRingSize: config.keyRingSize
            )
            return await configureE2EE(config, initialKey: initialKey)
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("Forward-Secrecy setup failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    /// Recovers from a `.keyMismatch` state by rotating to a fresh Forward-Secrecy epoch key
    /// and distributing wrapped envelopes to connected peers (never persists raw keys).
    @discardableResult
    public func recoverE2EEKeyMismatch() async -> Bool {
        do {
            let event = try await voiceTransport.recoverE2EEKeyMismatch()
            syncE2EEFromTransport(clearErrorOnActive: true)
            showToast("E2EE epoch recovered (epoch \(event.epoch), slot \(event.keyIndex))", type: .success)
            return true
        } catch {
            setE2EEError(code: nil, message: error.localizedDescription)
            showToast("E2EE recovery failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func recordE2EEPolicyConflict(code: String, message: String? = nil) -> String {
        let resolved = MumboE2EEPolicyError.message(forCode: code, fallback: message)
            ?? "E2EE policy conflict (409 \(code))."
        setE2EEError(code: code, message: resolved)
        return resolved
    }

    private func setE2EEError(code: String?, message: String) {
        let config = voiceTransport.e2eeConfiguration
        e2eeStatus = MumboE2EEStatus(
            enabled: config.enabled,
            state: voiceTransport.e2eeState,
            mode: config.mode,
            kdf: config.keyDerivationAlgorithm,
            keyIndex: voiceTransport.e2eeKeyIndex,
            epoch: voiceTransport.e2eeEpoch,
            epochID: voiceTransport.e2eeEpochID,
            forwardSecrecyFingerprint: voiceTransport.e2eeForwardSecrecyFingerprint,
            peerCount: voiceTransport.e2eePeerCount,
            lastRotationReason: voiceTransport.e2eeLastRotationReason,
            errorCode: code,
            error: message
        )
    }

    private func syncE2EEFromTransport(clearErrorOnActive: Bool = false) {
        let config = voiceTransport.e2eeConfiguration
        let state = voiceTransport.e2eeState
        let preserveError: Bool = {
            if clearErrorOnActive && state == .active {
                return false
            }
            if let existingCode = e2eeStatus.errorCode, MumboE2EEPolicyError.allConflictCodes.contains(existingCode) {
                return true
            }
            return state == .error || state == .keyMismatch
        }()
        let nextStatus = MumboE2EEStatus(
            enabled: config.enabled,
            state: state,
            mode: config.mode,
            kdf: config.keyDerivationAlgorithm,
            keyIndex: voiceTransport.e2eeKeyIndex,
            epoch: voiceTransport.e2eeEpoch,
            epochID: voiceTransport.e2eeEpochID,
            forwardSecrecyFingerprint: voiceTransport.e2eeForwardSecrecyFingerprint,
            peerCount: voiceTransport.e2eePeerCount,
            lastRotationReason: voiceTransport.e2eeLastRotationReason,
            errorCode: preserveError ? e2eeStatus.errorCode : nil,
            error: preserveError ? e2eeStatus.error : nil
        )
        if e2eeStatus != nextStatus {
            e2eeStatus = nextStatus
        }
    }

    private func handleE2EEDecryptionFailure(_ event: MumboE2EEDecryptionFailureEvent) {
        let message = "E2EE decryption failure (\(event.source.rawValue): \(event.reason)). Check shared key or rotate keys."
        setE2EEError(code: event.reason, message: message)
    }

    // MARK: - ACL-Gated Screen Share & Camera Controls

    @discardableResult
    public func toggleScreenShare(includeAppAudio: Bool = false) async -> Bool {
        await setScreenShareEnabled(!isScreenShareEnabled, includeAppAudio: includeAppAudio)
    }

    @discardableResult
    public func setScreenShareEnabled(_ enabled: Bool, includeAppAudio: Bool = false) async -> Bool {
        let previousEnabled = isScreenShareEnabled
        let previousBackend = screenShareCaptureBackend
        if enabled {
            guard case .connected = connectionState, activeChannelID != nil else {
                mediaError = MediaPublishError.notConnected.errorDescription
                showToast(MediaPublishError.notConnected.errorDescription ?? "Not connected.", type: .error)
                return false
            }
            guard voiceTransport.channelMediaACL.allowScreenShare else {
                mediaError = MediaPublishError.screenShareNotAllowed.errorDescription
                showToast(MediaPublishError.screenShareNotAllowed.errorDescription ?? "Screen share disabled.", type: .error)
                return false
            }
        }
        mediaOperationGeneration &+= 1
        let expectedGeneration = mediaOperationGeneration
        isScreenShareEnabled = enabled
        do {
            if enabled, isActiveChannelStreamSplit, activeLiveTokenRole != .broadcaster {
                let upgraded = try await ensureSplitStreamBroadcasterConnection(
                    expectedMediaGeneration: expectedGeneration
                )
                guard expectedGeneration == mediaOperationGeneration else { return false }
                if !upgraded {
                    // Server reported 409 stream_not_split; fall back to unsplit primary room.
                    await teardownSplitStreamRoom()
                }
            }
            try await voiceTransport.setScreenShareEnabled(enabled, includeAppAudio: includeAppAudio)
            guard expectedGeneration == mediaOperationGeneration else { return false }
            mediaError = nil
            syncMediaFromTransport()
            return true
        } catch {
            guard expectedGeneration == mediaOperationGeneration else { return false }
            // Roll back optimistically updated UI state to match transport on cancel/denial/error.
            isScreenShareEnabled = previousEnabled && voiceTransport.isScreenShareEnabled
            screenShareCaptureBackend = isScreenShareEnabled ? (voiceTransport.screenShareCaptureBackend ?? previousBackend) : nil
            syncMediaFromTransport()
            let sanitized = Self.redactErrorMessage(error.localizedDescription)
            mediaError = sanitized
            if isActiveChannelStreamSplit && voiceTransport.splitStreamState.status == .failed {
                splitStreamError = sanitized
            }
            showToast("Screen share failed: \(sanitized)", type: .error)
            return false
        }
    }

    @discardableResult
    public func toggleCamera() async -> Bool {
        await setCameraEnabled(!isCameraEnabled)
    }

    @discardableResult
    public func setCameraEnabled(_ enabled: Bool) async -> Bool {
        let previousEnabled = isCameraEnabled
        if enabled {
            guard case .connected = connectionState, activeChannelID != nil else {
                mediaError = MediaPublishError.notConnected.errorDescription
                showToast(MediaPublishError.notConnected.errorDescription ?? "Not connected.", type: .error)
                return false
            }
            guard voiceTransport.channelMediaACL.allowVideo else {
                mediaError = MediaPublishError.videoNotAllowed.errorDescription
                showToast(MediaPublishError.videoNotAllowed.errorDescription ?? "Camera disabled.", type: .error)
                return false
            }
        }
        mediaOperationGeneration &+= 1
        let expectedGeneration = mediaOperationGeneration
        isCameraEnabled = enabled
        do {
            try await voiceTransport.setCameraEnabled(enabled)
            guard expectedGeneration == mediaOperationGeneration else { return false }
            mediaError = nil
            syncMediaFromTransport()
            return true
        } catch {
            guard expectedGeneration == mediaOperationGeneration else { return false }
            isCameraEnabled = previousEnabled && voiceTransport.isCameraEnabled
            syncMediaFromTransport()
            mediaError = error.localizedDescription
            showToast("Camera failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async -> Bool {
        do {
            try await voiceTransport.setRemoteVideoTrackSubscribed(trackID: trackID, subscribed: subscribed)
            mediaError = nil
            syncMediaFromTransport()
            return true
        } catch {
            mediaError = error.localizedDescription
            showToast("Video subscription update failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    private func syncMediaFromTransport() {
        let nextMediaACL = voiceTransport.channelMediaACL
        if channelMediaACL != nextMediaACL {
            channelMediaACL = nextMediaACL
        }
        let nextScreenShareEnabled = voiceTransport.isScreenShareEnabled
        if isScreenShareEnabled != nextScreenShareEnabled {
            isScreenShareEnabled = nextScreenShareEnabled
        }
        let nextCameraEnabled = voiceTransport.isCameraEnabled
        if isCameraEnabled != nextCameraEnabled {
            isCameraEnabled = nextCameraEnabled
        }
        let nextCaptureBackend = voiceTransport.screenShareCaptureBackend
        if screenShareCaptureBackend != nextCaptureBackend {
            screenShareCaptureBackend = nextCaptureBackend
        }
        let nextRemoteVideoTracks = voiceTransport.remoteVideoTracks
        if remoteVideoTracks != nextRemoteVideoTracks {
            remoteVideoTracks = nextRemoteVideoTracks
        }
        let transportSplit = voiceTransport.splitStreamState
        if splitStreamError == nil || transportSplit.status == .connected || transportSplit.status == .failed {
            if splitStreamState != transportSplit {
                splitStreamState = transportSplit
            }
        }
        if transportSplit.status == .connected {
            if splitStreamError != nil {
                splitStreamError = nil
            }
        } else if transportSplit.status == .failed {
            let trimmed = transportSplit.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallback = "Live-Stream node disconnected."
            let nextError = Self.redactErrorMessage(trimmed.isEmpty ? fallback : trimmed)
            if splitStreamError != nextError {
                splitStreamError = nextError
            }
        }
        let presentIDs = Set(nextRemoteVideoTracks.map(\.id))
        // Do NOT union transport-side `isSubscribed` unconditionally into `activeWatchedTrackIDs`;
        // keep watch intent strictly controlled by explicit `watchLiveTrack` / capped `autoWatchLiveStreams`.
        let nextWatched = activeWatchedTrackIDs.intersection(presentIDs)
        if activeWatchedTrackIDs != nextWatched {
            activeWatchedTrackIDs = nextWatched
        }
        if let focused = focusedStageTrackID, !presentIDs.contains(focused) {
            let nextFocused = nextWatched.first ?? nextRemoteVideoTracks.first?.id
            if focusedStageTrackID != nextFocused {
                focusedStageTrackID = nextFocused
            }
        }
        if !nextRemoteVideoTracks.isEmpty && stageLayoutMode == .hidden {
            stageLayoutMode = .inline
        }
    }

    // MARK: - Split Live-Stream Node Coordination (#771)

    /// Retries connecting the secondary Live-Stream room on Node B without disturbing primary Voice.
    public func retrySplitStreamConnection() async {
        guard isActiveChannelStreamSplit,
              let channelID = activeChannelID,
              let voiceToken = activeJoinToken else {
            return
        }
        splitStreamError = nil
        await connectSplitStreamRoomNow(
            channelID: channelID,
            voiceToken: voiceToken,
            role: activeLiveTokenRole ?? .viewer,
            expectedSwitchGeneration: channelSwitchGeneration
        )
    }

    private func scheduleSplitStreamRoomConnect(
        channelID: String,
        voiceToken: String,
        role: LiveStreamTokenRole,
        expectedSwitchGeneration: UInt64
    ) {
        activeSplitStreamTask?.cancel()
        activeSplitStreamGeneration &+= 1
        let expectedSplitGeneration = activeSplitStreamGeneration
        splitStreamError = nil
        splitStreamState = SplitStreamRoomState(
            status: .connecting,
            streamNodeID: activeStreamNodeID,
            streamNodeRegion: activeStreamNodeRegion,
            liveRoomName: activeLiveRoomName
        )
        activeSplitStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.connectSplitStreamRoomNow(
                channelID: channelID,
                voiceToken: voiceToken,
                role: role,
                expectedSwitchGeneration: expectedSwitchGeneration,
                expectedSplitGeneration: expectedSplitGeneration
            )
        }
    }

    private func connectSplitStreamRoomNow(
        channelID: String,
        voiceToken: String,
        role: LiveStreamTokenRole,
        expectedSwitchGeneration: UInt64,
        expectedSplitGeneration: UInt64? = nil
    ) async {
        guard let apiClient else { return }
        let splitGen: UInt64
        if let expectedSplitGeneration {
            splitGen = expectedSplitGeneration
        } else {
            activeSplitStreamGeneration &+= 1
            splitGen = activeSplitStreamGeneration
        }
        splitStreamState = SplitStreamRoomState(
            status: .connecting,
            streamNodeID: activeStreamNodeID,
            streamNodeRegion: activeStreamNodeRegion,
            liveRoomName: activeLiveRoomName
        )
        do {
            let liveToken = try await apiClient.requestLiveJoinToken(
                channelID: channelID,
                role: role,
                bearerToken: voiceToken
            )
            guard !Task.isCancelled,
                  expectedSwitchGeneration == channelSwitchGeneration,
                  splitGen == activeSplitStreamGeneration,
                  activeChannelID == channelID else {
                return
            }
            activeStreamNodeID = liveToken.streamNodeID
            activeStreamNodeRegion = liveToken.streamNodeRegion
            activeLiveRoomName = liveToken.roomName
            try await voiceTransport.connectSplitStreamRoom(using: liveToken)
            guard !Task.isCancelled,
                  expectedSwitchGeneration == channelSwitchGeneration,
                  splitGen == activeSplitStreamGeneration,
                  activeChannelID == channelID else {
                return
            }
            activeLiveTokenRole = liveToken.role
            splitStreamError = nil
            splitStreamState = voiceTransport.splitStreamState
            syncMediaFromTransport()
        } catch let error as MumboAPIError where error.isStreamNotSplit {
            guard expectedSwitchGeneration == channelSwitchGeneration,
                  splitGen == activeSplitStreamGeneration else {
                return
            }
            await teardownSplitStreamRoom()
        } catch is CancellationError {
            return
        } catch {
            guard expectedSwitchGeneration == channelSwitchGeneration,
                  splitGen == activeSplitStreamGeneration,
                  activeChannelID == channelID else {
                return
            }
            // Volatile failure isolation: keep primary Voice connected on Node A.
            let redacted = Self.redactErrorMessage(error.localizedDescription)
            splitStreamError = redacted
            splitStreamState = SplitStreamRoomState(
                status: .failed,
                streamNodeID: activeStreamNodeID,
                streamNodeRegion: activeStreamNodeRegion,
                liveRoomName: activeLiveRoomName,
                errorMessage: redacted
            )
            mediaError = redacted
        }
    }

    /// Ensures the secondary Live-Stream room holds a `broadcaster` token before publishing screen share.
    /// Returns `false` if the server indicates the channel is no longer split (`409 stream_not_split`).
    private func ensureSplitStreamBroadcasterConnection(
        expectedMediaGeneration: UInt64
    ) async throws -> Bool {
        guard let apiClient,
              let channelID = activeChannelID,
              let voiceToken = activeJoinToken else {
            throw MediaPublishError.notConnected
        }
        activeSplitStreamTask?.cancel()
        activeSplitStreamGeneration &+= 1
        let splitGen = activeSplitStreamGeneration
        do {
            let liveToken = try await apiClient.requestLiveJoinToken(
                channelID: channelID,
                role: .broadcaster,
                bearerToken: voiceToken
            )
            guard expectedMediaGeneration == mediaOperationGeneration,
                  splitGen == activeSplitStreamGeneration else {
                throw CancellationError()
            }
            activeStreamNodeID = liveToken.streamNodeID
            activeStreamNodeRegion = liveToken.streamNodeRegion
            activeLiveRoomName = liveToken.roomName
            try await voiceTransport.connectSplitStreamRoom(using: liveToken)
            guard expectedMediaGeneration == mediaOperationGeneration,
                  splitGen == activeSplitStreamGeneration,
                  voiceTransport.splitStreamState.status == .connected else {
                throw CancellationError()
            }
            activeLiveTokenRole = .broadcaster
            splitStreamError = nil
            splitStreamState = voiceTransport.splitStreamState
            return true
        } catch let error as MumboAPIError where error.isStreamNotSplit {
            return false
        }
    }

    private func teardownSplitStreamRoom() async {
        clearSplitStreamSessionState()
        await voiceTransport.disconnectSplitStreamRoom()
    }

    private func clearSplitStreamSessionState() {
        activeSplitStreamTask?.cancel()
        activeSplitStreamTask = nil
        activeSplitStreamGeneration &+= 1
        splitStreamState = .disconnected
        splitStreamError = nil
        isActiveChannelStreamSplit = false
        activeStreamNodeID = nil
        activeStreamNodeRegion = nil
        activeLiveRoomName = nil
        activeLiveTokenRole = nil
    }

    private static func redactErrorMessage(_ raw: String) -> String {
        var sanitized = raw
        if let regex = try? NSRegularExpression(pattern: #"wss?://[^\s\)]+"#) {
            let matches = regex.matches(in: sanitized, range: NSRange(sanitized.startIndex..., in: sanitized)).reversed()
            for match in matches {
                if let range = Range(match.range, in: sanitized) {
                    let original = String(sanitized[range])
                    sanitized.replaceSubrange(range, with: mumboRedactedURLString(original))
                }
            }
        }
        if let jwtRegex = try? NSRegularExpression(pattern: #"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#) {
            sanitized = jwtRegex.stringByReplacingMatches(
                in: sanitized,
                range: NSRange(sanitized.startIndex..., in: sanitized),
                withTemplate: "[REDACTED_JWT]"
            )
        }
        return sanitized
    }

    private func resetLiveStageSessionState() {
        wipeActiveWhipSecret()
        activeWhipSession = nil
        whipError = nil
        whipPasswordRequiredChannelID = nil
        isGoLiveSheetPresented = false
        activeWatchedTrackIDs = []
        focusedStageTrackID = nil
        stageLayoutMode = .hidden
    }

    // MARK: - LiveStage & WHIP Controls (#486)

    /// Number of active live streams per channel for `ChannelTreeView` `LIVE` badges.
    public var liveStreamCountByChannel: [String: Int] {
        var counts: [String: Int] = [:]
        for (channelID, streams) in liveStreamsByChannel {
            let active = streams.filter(\.isActive).count
            if active > 0 {
                counts[channelID] = active
            }
        }
        return counts
    }

    /// Active live streams for a given channel.
    public func activeLiveStreams(for channelID: String) -> [LiveStream] {
        (liveStreamsByChannel[channelID] ?? []).filter(\.isActive)
    }

    /// Returns the pure LiveStage snapshot for the specified channel.
    public func liveStageState(for channelID: String) -> LiveStageState {
        LiveStageState(
            channelID: channelID,
            streams: activeLiveStreams(for: channelID),
            meta: channelLiveMetaByChannel[channelID],
            watchedTrackIDs: activeWatchedTrackIDs,
            focusedTrackID: focusedStageTrackID,
            layoutMode: stageLayoutMode,
            streamVolumes: streamAudioVolumes,
            mutedTrackIDs: streamAudioMutedIDs
        )
    }

    /// Fetches sanitized channel live stream metadata and applies on-demand subscription gating.
    public func refreshChannelLiveStreams(
        channelID: String,
        expectedSwitchGeneration: UInt64? = nil
    ) async {
        guard let apiClient else { return }
        let token = (channelID == activeChannelID) ? activeJoinToken : nil
        do {
            let response = try await apiClient.fetchChannelLiveStreams(channelID: channelID, bearerToken: token)
            if let expectedSwitchGeneration, expectedSwitchGeneration != channelSwitchGeneration {
                return
            }
            liveStreamsByChannel[channelID] = response.streams
            channelLiveMetaByChannel[channelID] = response.meta
            if channelID == activeChannelID {
                applyAutoWatchPolicyIfNeeded(for: channelID, maxConcurrent: response.maxConcurrentStreams)
                if response.streams.contains(where: \.isActive) && stageLayoutMode == .hidden {
                    stageLayoutMode = .inline
                }
            }
        } catch {
            // Silently ignore transient live metadata fetch errors during channel switch.
        }
    }

    private func applyAutoWatchPolicyIfNeeded(for channelID: String, maxConcurrent: Int) {
        guard channelID == activeChannelID, preferences.autoWatchLiveStreams else {
            return
        }
        let cap = max(1, maxConcurrent)
        var scheduledCount = activeWatchedTrackIDs.count
        var toWatch: [String] = []
        for trackID in remoteVideoTracks.map(\.id) {
            if scheduledCount >= cap { break }
            guard !activeWatchedTrackIDs.contains(trackID) else { continue }
            toWatch.append(trackID)
            scheduledCount += 1
        }
        guard !toWatch.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for trackID in toWatch {
                await self.watchLiveTrack(trackID: trackID)
            }
        }
    }

    /// Explicitly subscribes to a remote video track (on-demand watch).
    @discardableResult
    public func watchLiveTrack(trackID: String) async -> Bool {
        let ok = await setRemoteVideoTrackSubscribed(trackID: trackID, subscribed: true)
        if ok {
            activeWatchedTrackIDs.insert(trackID)
            if focusedStageTrackID == nil {
                focusedStageTrackID = trackID
            }
            if stageLayoutMode == .hidden {
                stageLayoutMode = .inline
            }
        }
        return ok
    }

    /// Unsubscribes from a remote video track and releases bandwidth.
    @discardableResult
    public func stopWatchingLiveTrack(trackID: String) async -> Bool {
        let ok = await setRemoteVideoTrackSubscribed(trackID: trackID, subscribed: false)
        activeWatchedTrackIDs.remove(trackID)
        if focusedStageTrackID == trackID {
            focusedStageTrackID = activeWatchedTrackIDs.first
        }
        return ok
    }

    public func focusStageTrack(trackID: String?) {
        focusedStageTrackID = trackID
        if trackID != nil, stageLayoutMode == .hidden {
            stageLayoutMode = .inline
        }
        if let trackID, !activeWatchedTrackIDs.contains(trackID) {
            Task { @MainActor [weak self] in
                await self?.watchLiveTrack(trackID: trackID)
            }
        }
    }

    public func setStreamAudioVolume(trackID: String, volume: Double) async {
        let clamped = max(0.0, min(2.0, volume.isFinite ? volume : 1.0))
        streamAudioVolumes[trackID] = clamped
        await voiceTransport.setRemoteStreamAudioVolume(trackID: trackID, volume: clamped)
    }

    public func toggleStreamAudioMute(trackID: String) async {
        let willMute = !streamAudioMutedIDs.contains(trackID)
        if willMute {
            streamAudioMutedIDs.insert(trackID)
        } else {
            streamAudioMutedIDs.remove(trackID)
        }
        await voiceTransport.setRemoteStreamAudioMuted(trackID: trackID, muted: willMute)
    }

    public func streamAudioVolume(for trackID: String) -> Double {
        streamAudioVolumes[trackID] ?? 1.0
    }

    public func isStreamAudioMuted(trackID: String) -> Bool {
        streamAudioMutedIDs.contains(trackID)
    }

    public func videoQoSSnapshot(for trackID: String) -> VideoQoSSnapshot? {
        voiceTransport.videoQoSSnapshot(for: trackID)
    }

    public func setStageLayoutMode(_ mode: LiveStageLayoutMode) {
        stageLayoutMode = mode
    }

    /// Starts Track 1 Direct Screen Share using quality preset and echo-preventing audio config.
    @discardableResult
    public func startDirectScreenShare(config: ScreenShareCaptureOptionsConfig) async -> Bool {
        let previousEnabled = isScreenShareEnabled
        let previousBackend = screenShareCaptureBackend
        guard case .connected = connectionState, activeChannelID != nil else {
            mediaError = MediaPublishError.notConnected.errorDescription
            showToast(MediaPublishError.notConnected.errorDescription ?? "Not connected.", type: .error)
            return false
        }
        guard voiceTransport.channelMediaACL.allowScreenShare else {
            mediaError = MediaPublishError.screenShareNotAllowed.errorDescription
            showToast(MediaPublishError.screenShareNotAllowed.errorDescription ?? "Screen share disabled.", type: .error)
            return false
        }
        mediaOperationGeneration &+= 1
        let expectedGeneration = mediaOperationGeneration
        isScreenShareEnabled = true
        do {
            var safeConfig = config
            safeConfig.excludeCurrentProcessAudio = true
            try await voiceTransport.setScreenShareEnabled(true, config: safeConfig)
            guard expectedGeneration == mediaOperationGeneration else { return false }
            mediaError = nil
            syncMediaFromTransport()
            return true
        } catch {
            guard expectedGeneration == mediaOperationGeneration else { return false }
            isScreenShareEnabled = previousEnabled && voiceTransport.isScreenShareEnabled
            screenShareCaptureBackend = isScreenShareEnabled ? (voiceTransport.screenShareCaptureBackend ?? previousBackend) : nil
            syncMediaFromTransport()
            mediaError = error.localizedDescription
            showToast("Screen share failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func stopDirectScreenShare() async -> Bool {
        await setScreenShareEnabled(false, includeAppAudio: false)
    }

    /// Starts Track 2 WHIP Ingress. Fails closed on E2EE channels and never persists/logs `stream_key`.
    @discardableResult
    public func startWhipIngress(
        title: String? = nil,
        preset: LiveWhipPreset = .bypass,
        password: String? = nil
    ) async -> Bool {
        guard let apiClient, let channelID = activeChannelID, let bearerToken = activeJoinToken else {
            whipError = "Join a voice channel before creating a WHIP stream key."
            return false
        }
        if let channel = channels.first(where: { $0.id == channelID }), channel.isE2EEEnabled {
            whipError = "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead."
            return false
        }
        if let meta = channelLiveMetaByChannel[channelID], meta.e2eeEnabled {
            whipError = "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead."
            return false
        }
        isWhipOperationInFlight = true
        whipError = nil
        whipPasswordRequiredChannelID = nil
        defer { isWhipOperationInFlight = false }
        do {
            let request = CreateWhipIngressRequest(title: title, preset: preset, password: password)
            let response = try await apiClient.createWhipIngress(
                channelID: channelID,
                request: request,
                bearerToken: bearerToken
            )
            wipeActiveWhipSecret()
            activeWhipSession = ActiveWhipSession(response: response)
            await refreshChannelLiveStreams(channelID: channelID)
            return true
        } catch let MumboAPIError.httpError(statusCode, code, _) where statusCode == 403 && (code == "channel_password_required" || code == "invalid_channel_password") {
            whipPasswordRequiredChannelID = channelID
            whipError = LiveStageErrorMapper.message(for: MumboAPIError.httpError(statusCode: statusCode, code: code, message: ""))
            return false
        } catch {
            wipeActiveWhipSecret()
            activeWhipSession = nil
            whipError = LiveStageErrorMapper.message(for: error)
            return false
        }
    }

    /// Rotates the WHIP stream key by deleting the existing ingress and creating a new one.
    @discardableResult
    public func resetWhipIngress(
        title: String? = nil,
        preset: LiveWhipPreset = .bypass,
        password: String? = nil
    ) async -> Bool {
        let existingTitle = title ?? activeWhipSession?.title
        let existingPreset = activeWhipSession?.preset ?? preset
        wipeActiveWhipSecret()
        if let apiClient, let session = activeWhipSession, let bearerToken = activeJoinToken {
            _ = try? await apiClient.deleteWhipIngress(
                channelID: session.channelID,
                ingressID: session.ingressID,
                bearerToken: bearerToken
            )
        }
        activeWhipSession = nil
        return await startWhipIngress(title: existingTitle, preset: existingPreset, password: password)
    }

    /// Stops and deletes the active WHIP ingress and immediately wipes the in-memory `stream_key`.
    @discardableResult
    public func stopWhipIngress() async -> Bool {
        let session = activeWhipSession
        wipeActiveWhipSecret()
        activeWhipSession = nil
        whipError = nil
        whipPasswordRequiredChannelID = nil
        guard let apiClient, let session, let bearerToken = activeJoinToken else {
            return true
        }
        isWhipOperationInFlight = true
        defer { isWhipOperationInFlight = false }
        do {
            _ = try await apiClient.deleteWhipIngress(
                channelID: session.channelID,
                ingressID: session.ingressID,
                bearerToken: bearerToken
            )
            await refreshChannelLiveStreams(channelID: session.channelID)
            return true
        } catch let MumboAPIError.httpError(statusCode, code, _) where statusCode == 404 && code == "ingress_not_found" {
            await refreshChannelLiveStreams(channelID: session.channelID)
            return true
        } catch {
            whipError = LiveStageErrorMapper.message(for: error)
            return false
        }
    }

    /// Marks that the user explicitly copied the one-time stream key in the current modal session.
    public func markWhipStreamKeyCopied() {
        activeWhipSession?.hasCopiedStreamKey = true
    }

    /// Zeroizes the in-memory WHIP `stream_key` bytes immediately without stopping a live remote stream.
    public func wipeActiveWhipSecret() {
        activeWhipSession?.wipeSecret()
    }

    /// Closes the Go Live sheet and immediately wipes any in-memory `stream_key`.
    public func dismissGoLiveSheet() {
        wipeActiveWhipSecret()
        isGoLiveSheetPresented = false
        whipError = nil
        whipPasswordRequiredChannelID = nil
    }

    private func applyLiveStreamEvent(_ event: MumboServerEvent) {
        guard let stream = event.liveStream else { return }
        let channelID = stream.channelID.isEmpty ? (event.channelID ?? "") : stream.channelID
        guard !channelID.isEmpty else { return }
        var list = liveStreamsByChannel[channelID] ?? []
        switch event.type {
        case "live_stream_started", "live_stream_updated":
            if let idx = list.firstIndex(where: { $0.streamID == stream.streamID }) {
                list[idx] = stream
            } else {
                list.append(stream)
            }
            if !stream.isActive {
                list.removeAll { $0.streamID == stream.streamID }
            }
        case "live_stream_ended":
            list.removeAll { $0.streamID == stream.streamID }
            if let trackSID = stream.trackSID {
                activeWatchedTrackIDs.remove(trackSID)
                if focusedStageTrackID == trackSID {
                    focusedStageTrackID = activeWatchedTrackIDs.first
                }
            }
        default:
            break
        }
        if list.isEmpty {
            liveStreamsByChannel.removeValue(forKey: channelID)
        } else {
            liveStreamsByChannel[channelID] = list
        }
        if let existingMeta = channelLiveMetaByChannel[channelID] {
            channelLiveMetaByChannel[channelID] = ChannelLiveMeta(
                channelID: existingMeta.channelID,
                roomName: existingMeta.roomName,
                e2eeEnabled: existingMeta.e2eeEnabled,
                whipAvailable: existingMeta.whipAvailable,
                maxConcurrentStreams: existingMeta.maxConcurrentStreams,
                activeCount: list.filter(\.isActive).count
            )
        }
    }

    // MARK: - Text & Byte Streams (with #216-Aligned Deduplication Key)

    @discardableResult
    public func sendTextStream(
        _ text: String,
        topic: String = MumboRealtimeTopics.textChat,
        operation: MumboTextMessage.Operation = .create,
        generated: Bool = false,
        destinationIdentities: [String] = []
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard case .connected = connectionState, activeChannelID != nil else {
            showToast("Join a voice channel to send text streams.", type: .error)
            return false
        }
        do {
            try await voiceTransport.sendTextStream(
                trimmed,
                topic: topic,
                operation: operation,
                generated: generated,
                destinationIdentities: destinationIdentities
            )
            return true
        } catch {
            showToast("Text stream failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    @discardableResult
    public func sendByteStream(
        _ data: Data,
        topic: String = MumboRealtimeTopics.bytesAttachment,
        name: String? = nil,
        mimeType: String = "application/octet-stream",
        destinationIdentities: [String] = [],
        onProgress: ((Double) -> Void)? = nil
    ) async -> Bool {
        guard case .connected = connectionState, activeChannelID != nil else {
            showToast("Join a voice channel to send files.", type: .error)
            return false
        }
        let displayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "payload.bin"
        let transferID = "send-\(UUID().uuidString.lowercased())"
        upsertTransferProgress(
            MumboByteTransferProgress(
                id: transferID,
                topic: topic,
                name: displayName,
                direction: .send,
                bytesTransferred: 0,
                totalBytes: data.count,
                state: .inProgress
            )
        )
        onProgress?(0.0)
        do {
            try await voiceTransport.sendByteStream(
                data,
                topic: topic,
                name: displayName,
                mimeType: mimeType,
                destinationIdentities: destinationIdentities
            )
            upsertTransferProgress(
                MumboByteTransferProgress(
                    id: transferID,
                    topic: topic,
                    name: displayName,
                    direction: .send,
                    bytesTransferred: data.count,
                    totalBytes: data.count,
                    state: .completed
                )
            )
            onProgress?(1.0)
            showToast("Sent \(displayName)", type: .success)
            return true
        } catch {
            upsertTransferProgress(
                MumboByteTransferProgress(
                    id: transferID,
                    topic: topic,
                    name: displayName,
                    direction: .send,
                    bytesTransferred: 0,
                    totalBytes: data.count,
                    state: .failed(error.localizedDescription)
                )
            )
            showToast("File transfer failed: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    private func upsertTransferProgress(_ progress: MumboByteTransferProgress) {
        if let idx = byteTransferProgress.firstIndex(where: { $0.id == progress.id }) {
            byteTransferProgress[idx] = progress
        } else {
            byteTransferProgress.insert(progress, at: 0)
            if byteTransferProgress.count > 20 {
                byteTransferProgress = Array(byteTransferProgress.prefix(20))
            }
        }
    }

    private func appendChatMessage(_ message: MumboChatMessage) {
        upsertChannelMessage(message, fromHistory: false)
    }

    private func upsertChannelMessage(_ message: MumboChatMessage, fromHistory: Bool, isReplayed: Bool = false) {
        let targetChannelID = message.channelID.isEmpty ? (activeChannelID ?? "root") : message.channelID
        let idKey = MumboChatMessage.makeDeduplicationKey(channelID: targetChannelID, messageID: message.id)
        let clientKey = MumboChatMessage.makeClientMsgDeduplicationKey(channelID: targetChannelID, clientMsgID: message.clientMsgID)
        var list = chatMessagesByChannel[targetChannelID] ?? []

        // Deduplicate & reconcile by client_msg_id, UUID, or serverMessageID.
        if let existingIdx = list.firstIndex(where: {
            $0.clientMsgID == message.clientMsgID
                || $0.id == message.id
                || (message.serverMessageID != nil && $0.serverMessageID == message.serverMessageID)
        }) {
            let existing = list[existingIdx]
            let shouldReconcileServerState = message.serverMessageID != nil
                && (existing.serverMessageID == nil
                    || existing.deliveryState != .sent
                    || fromHistory
                    || message.editedAt != existing.editedAt
                    || message.deletedAt != existing.deletedAt
                    || message.reactions != existing.reactions
                    || message.body != existing.body
                    || message.replyToID != existing.replyToID)
            if shouldReconcileServerState {
                let tsFormatter = ISO8601DateFormatter()
                tsFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let reconciled = existing.reconciled(with: MumboMessage(
                    id: message.serverMessageID!,
                    seq: message.seq ?? existing.seq ?? 0,
                    clientMsgID: message.clientMsgID,
                    scope: message.kind == .treeBroadcast ? .tree : .channel,
                    channelID: targetChannelID,
                    senderIdentity: message.senderID,
                    senderDisplayName: message.senderName,
                    body: message.body,
                    format: message.format,
                    replyToID: message.replyToID,
                    attachmentIDs: message.attachmentIDs.isEmpty ? nil : message.attachmentIDs,
                    mentionIdentities: message.mentionIdentities.isEmpty ? nil : message.mentionIdentities,
                    mentionAll: message.mentionAll ? true : nil,
                    createdAt: tsFormatter.string(from: message.sentAt),
                    editedAt: message.editedAt.map { tsFormatter.string(from: $0) },
                    deletedAt: message.deletedAt.map { tsFormatter.string(from: $0) },
                    reactions: message.reactions
                ))
                if reconciled != existing {
                    list[existingIdx] = reconciled
                    chatMessagesByChannel[targetChannelID] = list
                }
            }
            seenMessageIDsByChannel[targetChannelID, default: []].insert(idKey)
            seenClientMsgKeysByChannel[targetChannelID, default: []].insert(clientKey)
            return
        }
        if seenMessageIDsByChannel[targetChannelID]?.contains(idKey) == true
            || seenClientMsgKeysByChannel[targetChannelID]?.contains(clientKey) == true {
            return
        }

        if message.kind == .systemEvent && MumboSystemEventSynthesizer.isAdjacentDuplicate(message, in: list) {
            return
        }

        seenMessageIDsByChannel[targetChannelID, default: []].insert(idKey)
        seenClientMsgKeysByChannel[targetChannelID, default: []].insert(clientKey)
        if fromHistory {
            list.append(message)
            list.sort { lhs, rhs in
                if lhs.sentAt != rhs.sentAt { return lhs.sentAt < rhs.sentAt }
                if let lSeq = lhs.seq, let rSeq = rhs.seq, lSeq != rSeq { return lSeq < rSeq }
                return lhs.clientMsgID < rhs.clientMsgID
            }
        } else {
            list.append(message)
        }
        chatMessagesByChannel[targetChannelID] = list

        if !fromHistory && !isReplayed && message.kind != .systemEvent {
            clearTypingParticipant(channelID: targetChannelID, identity: message.senderID)
            let isFromSelf = (message.senderID == effectiveLocalIdentity)
            let isFocused = isChannelFocusedForNotifications(targetChannelID)
            let isReadFocused = isFocusedChannelEligibleForAutoRead(targetChannelID)
            let isIgnored = isParticipantIgnored(message.senderID)
            let isMentioningMe = MumboMentionParser.isMentioning(
                message: message,
                localIdentity: effectiveLocalIdentity
            )
            unreadTracker.recordChannelMessage(
                channelID: targetChannelID,
                isFocused: isReadFocused,
                isFromSelf: isFromSelf,
                isIgnored: isIgnored
            )
            if isMentioningMe {
                unreadTracker.recordChannelMention(
                    channelID: targetChannelID,
                    isFocused: isReadFocused,
                    isFromSelf: isFromSelf,
                    isIgnored: isIgnored
                )
            }
            syncUnreadCounts()
            if !isFromSelf && message.senderID != "local" && !isIgnored {
                let sender = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                let announcementText = sender.isEmpty ? message.body : "\(sender): \(message.body)"
                if isMentioningMe {
                    if MumboMentionParser.shouldNotifyMention(
                        notificationsEnabled: preferences.notificationsEnabled,
                        chatMentionEnabled: preferences.notificationPreferences.chatMention,
                        isFromSelf: isFromSelf,
                        isIgnored: isIgnored,
                        isMentioningSelf: isMentioningMe,
                        isFocused: isFocused
                    ) {
                        onMentionNotification?(message, targetChannelID)
                        ttsAnnouncer.announce(.chatMessageReceived, text: announcementText)
                    }
                } else {
                    ttsAnnouncer.announce(.chatMessageReceived, text: announcementText)
                }
            }
        }
    }

    private func resolvedDirectPeerMetadata(for peerIdentity: String) -> (displayName: String?, hasAvatar: Bool?, avatarETag: String?) {
        let existing = directConversations.first { $0.peerIdentity == peerIdentity }
        let profile = userProfilesByID[peerIdentity]
        let participant = serverParticipants.first { $0.identity == peerIdentity }
        let displayName = [
            profile?.displayName,
            participant?.displayName,
            existing?.peerDisplayName
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
        let hasAvatar = profile?.hasAvatar ?? existing?.peerHasAvatar
        let avatarETag = [
            profile?.avatarETag,
            avatarVersionsByID[peerIdentity],
            existing?.peerAvatarETag
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
        return (displayName, hasAvatar, avatarETag)
    }

    private func upsertDirectConversation(from message: MumboChatMessage, peerIdentity: String) {
        let tsFormatter = ISO8601DateFormatter()
        tsFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let existingIdx = directConversations.firstIndex { $0.peerIdentity == peerIdentity }
        let existing = existingIdx.map { directConversations[$0] }
        let meta = resolvedDirectPeerMetadata(for: peerIdentity)
        let messageDisplayName: String? = {
            if message.senderID == peerIdentity {
                let trimmed = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if message.recipientID == peerIdentity {
                let trimmed = message.recipientName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }()
        let resolvedName = meta.displayName ?? messageDisplayName ?? existing?.peerDisplayName
        let resolvedTimestamp: String = {
            if let existingDate = existing?.lastMessageDate, existingDate > message.sentAt {
                return existing!.lastMessageAt
            }
            return tsFormatter.string(from: message.sentAt)
        }()
        let isNewerOrSame: Bool = {
            guard let existing else { return true }
            if let existingDate = existing.lastMessageDate {
                if message.sentAt != existingDate {
                    return message.sentAt > existingDate
                }
            }
            let incomingSeq = message.seq ?? 0
            if incomingSeq > 0 && existing.lastMessageSeq > 0 && incomingSeq != existing.lastMessageSeq {
                return incomingSeq >= existing.lastMessageSeq
            }
            if existing.lastMessageID == message.clientMsgID || (message.serverMessageID != nil && existing.lastMessageID == message.serverMessageID) {
                return true
            }
            return true
        }()
        let preview = isNewerOrSame
            ? MumboDirectMessagePolicy.formatPreview(body: message.body, attachmentCount: message.attachmentIDs.count)
            : (existing?.lastMessagePreview ?? "")
        let lastID = isNewerOrSame
            ? (message.serverMessageID ?? message.clientMsgID)
            : (existing?.lastMessageID ?? message.clientMsgID)
        let lastSeq = isNewerOrSame
            ? (message.seq ?? existing?.lastMessageSeq ?? 0)
            : (existing?.lastMessageSeq ?? 0)
        let lastSender = isNewerOrSame
            ? message.senderID
            : (existing?.lastMessageSenderIdentity ?? message.senderID)
        let updated = MumboDirectConversation(
            peerIdentity: peerIdentity,
            peerDisplayName: resolvedName,
            peerHasAvatar: meta.hasAvatar,
            peerAvatarETag: meta.avatarETag,
            lastMessageID: lastID,
            lastMessageSeq: lastSeq,
            lastMessagePreview: preview,
            lastMessageSenderIdentity: lastSender,
            lastMessageAt: resolvedTimestamp,
            unreadCount: unreadTracker.count(forDirectPeer: peerIdentity)
        )
        var next = directConversations
        if let existingIdx {
            next[existingIdx] = updated
        } else {
            next.append(updated)
        }
        directConversationsMutationGeneration &+= 1
        directConversations = MumboDirectMessagePolicy.sortConversations(next)
    }

    private func upsertDirectMessage(_ message: MumboChatMessage, peerIdentity: String, fromHistory: Bool, isReplayed: Bool = false) {
        let clientKey = MumboChatMessage.makeClientMsgDeduplicationKey(channelID: "pm:\(peerIdentity)", clientMsgID: message.clientMsgID)
        var list = directMessagesByPeer[peerIdentity] ?? []
        if let existingIdx = list.firstIndex(where: {
            $0.clientMsgID == message.clientMsgID
                || $0.id == message.id
                || (message.serverMessageID != nil && $0.serverMessageID == message.serverMessageID)
        }) {
            let existing = list[existingIdx]
            let shouldReconcileServerState = message.serverMessageID != nil
                && (existing.serverMessageID == nil
                    || existing.deliveryState != .sent
                    || fromHistory
                    || message.editedAt != existing.editedAt
                    || message.deletedAt != existing.deletedAt
                    || message.reactions != existing.reactions
                    || message.body != existing.body
                    || message.replyToID != existing.replyToID)
            if shouldReconcileServerState {
                let tsFormatter = ISO8601DateFormatter()
                tsFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let reconciled = existing.reconciled(with: MumboMessage(
                    id: message.serverMessageID!,
                    seq: message.seq ?? existing.seq ?? 0,
                    clientMsgID: message.clientMsgID,
                    scope: .direct,
                    senderIdentity: message.senderID,
                    senderDisplayName: message.senderName,
                    recipientIdentity: message.recipientID,
                    body: message.body,
                    format: message.format,
                    replyToID: message.replyToID,
                    attachmentIDs: message.attachmentIDs.isEmpty ? nil : message.attachmentIDs,
                    createdAt: tsFormatter.string(from: message.sentAt),
                    editedAt: message.editedAt.map { tsFormatter.string(from: $0) },
                    deletedAt: message.deletedAt.map { tsFormatter.string(from: $0) },
                    reactions: message.reactions
                ))
                if reconciled != existing {
                    list[existingIdx] = reconciled
                    directMessagesByPeer[peerIdentity] = list
                    upsertDirectConversation(from: reconciled, peerIdentity: peerIdentity)
                }
            }
            seenClientMsgKeysByPeer[peerIdentity, default: []].insert(clientKey)
            return
        }
        if seenClientMsgKeysByPeer[peerIdentity]?.contains(clientKey) == true {
            return
        }
        seenClientMsgKeysByPeer[peerIdentity, default: []].insert(clientKey)
        list.append(message)
        if fromHistory {
            list.sort { lhs, rhs in
                if lhs.sentAt != rhs.sentAt { return lhs.sentAt < rhs.sentAt }
                if let lSeq = lhs.seq, let rSeq = rhs.seq, lSeq != rSeq { return lSeq < rSeq }
                return lhs.clientMsgID < rhs.clientMsgID
            }
        }
        directMessagesByPeer[peerIdentity] = list

        if !fromHistory {
            clearDirectTypingParticipant(peerIdentity: peerIdentity, identity: message.senderID)
            let isFromSelf = (message.senderID == effectiveLocalIdentity)
            let isFocused = isDirectPeerFocusedForNotifications(peerIdentity)
            let isReadFocused = isFocusedDirectPeerEligibleForAutoRead(peerIdentity)
            let isIgnored = isParticipantIgnored(message.senderID)
            if !isReplayed {
                unreadTracker.recordDirectMessage(
                    peerID: peerIdentity,
                    isFocused: isReadFocused,
                    isFromSelf: isFromSelf,
                    isIgnored: isIgnored
                )
            }
            if !isIgnored || isFromSelf {
                upsertDirectConversation(from: message, peerIdentity: peerIdentity)
            }
            syncUnreadCounts()
            if !isReplayed,
               MumboDirectMessagePolicy.shouldNotifyDirectMessage(
                   notificationsEnabled: preferences.notificationsEnabled,
                   directMessageEnabled: preferences.notificationPreferences.directMessage,
                   isFromSelf: isFromSelf || message.senderID == "local",
                   isIgnored: isIgnored,
                   isFocused: isFocused
               ) {
                onDirectMessageNotification?(message, peerIdentity)
                ttsAnnouncer.announce(.chatMessageReceived, text: "New direct message")
            }
        }
    }

    private func updateServerParticipants(_ next: [PresenceParticipant]) {
        let previous = serverParticipants
        guard hasLoadedInitialPresence else {
            if previous != next {
                serverParticipants = next
            }
            hasLoadedInitialPresence = true
            return
        }
        guard previous != next else {
            return
        }
        serverParticipants = next
        let channelsByID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let events = MumboSystemEventSynthesizer.diff(
            previous: previous,
            next: next,
            channelsByID: channelsByID,
            localIdentity: effectiveLocalIdentity
        )
        for event in events {
            upsertChannelMessage(event, fromHistory: false)
        }
    }

    private func appendTextStream(_ message: MumboTextMessage) {
        let targetChannelID = message.channelID.isEmpty ? (activeChannelID ?? "root") : message.channelID
        let dedupKey = MumboChatMessage.makeDeduplicationKey(channelID: targetChannelID, messageID: message.id)
        if seenTextStreamKeysByChannel[targetChannelID, default: []].contains(dedupKey) {
            return
        }
        seenTextStreamKeysByChannel[targetChannelID, default: []].insert(dedupKey)
        textStreamEventsByChannel[targetChannelID, default: []].append(message)
        if message.topic == MumboRealtimeTopics.textChat {
            upsertChannelMessage(message.asChatMessage(), fromHistory: false)
        }
    }

    private func appendByteStream(_ message: MumboByteStreamMessage) {
        let targetChannelID = message.channelID.isEmpty ? (activeChannelID ?? "root") : message.channelID
        if let existing = byteStreamsByChannel[targetChannelID],
           existing.contains(where: { $0.id == message.id }) {
            return
        }
        byteStreamsByChannel[targetChannelID, default: []].append(message)
        let isLocalEcho = message.senderID == (effectiveLocalIdentity ?? "local")
        if !isLocalEcho {
            upsertTransferProgress(
                MumboByteTransferProgress(
                    id: "recv-\(message.id)",
                    topic: message.topic,
                    name: message.name ?? "received.bin",
                    direction: .receive,
                    bytesTransferred: message.data.count,
                    totalBytes: message.data.count,
                    state: .completed
                )
            )
        }
    }

    // MARK: - Deep Link Routing (`mumbo://`)

    @discardableResult
    public func handleDeepLink(_ url: URL, performActions: Bool = true) -> MumboDeepLinkAction? {
        handleDeepLink(url.absoluteString, performActions: performActions)
    }

    @discardableResult
    public func handleDeepLink(_ rawURLString: String, performActions: Bool = true) -> MumboDeepLinkAction? {
        let parsed: MumboDeepLink
        do {
            parsed = try MumboDeepLink.parse(rawURLString)
        } catch {
            showToast(error.localizedDescription, type: .error)
            return nil
        }

        let action = MumboDeepLinkAction.resolveAction(
            for: parsed,
            activeServerURL: activeBookmark?.baseURLString
        )

        guard performActions else {
            return action
        }

        switch action {
        case let .connectToServer(target):
            Task { await connectFromDeepLink(target) }
        case let .switchChannel(channelID, channelPath):
            if let channel = resolveChannel(channelID: channelID, channelPath: channelPath) {
                Task { await joinChannel(channel) }
            } else {
                showToast("Deep link target channel was not found on the active server.", type: .error)
            }
        case let .confirmServerSwitch(currentServerURL, target):
            pendingServerSwitch = MumboPendingDeepLinkSwitch(
                currentServerURL: currentServerURL,
                target: target
            )
        }
        return action
    }

    public func confirmPendingDeepLinkSwitch() async {
        guard let pending = pendingServerSwitch else { return }
        pendingServerSwitch = nil
        await connectFromDeepLink(pending.target)
    }

    public func cancelPendingDeepLinkSwitch() {
        pendingServerSwitch = nil
    }

    public func resolveChannel(channelID: String?, channelPath: String?) -> MumboChannel? {
        if let id = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
           let direct = channels.first(where: { $0.id == id }) {
            return direct
        }
        guard let rawPath = channelPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
            return nil
        }
        let segments = rawPath.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !segments.isEmpty else { return nil }
        if segments.count == 1 {
            return channels.first(where: { $0.name.localizedCaseInsensitiveCompare(segments[0]) == .orderedSame })
        }
        var currentParentID: String?
        var match: MumboChannel?
        for (index, segment) in segments.enumerated() {
            let candidates = channels.filter { channel in
                channel.name.localizedCaseInsensitiveCompare(segment) == .orderedSame
                    && (index == 0 || channel.parentID == currentParentID)
            }
            guard let found = candidates.first else { return nil }
            match = found
            currentParentID = found.id
        }
        return match
    }

    private func connectFromDeepLink(_ target: MumboDeepLink) async {
        let existingBookmark = bookmarks.first { bookmark in
            (try? MumboServerURLNormalizer.canonicalKey(bookmark.baseURLString)) == target.canonicalServerURL
        }
        let fallbackIdentity = existingBookmark?.identity ?? activeBookmark?.identity ?? "mumbo-user"
        let displayName = target.displayName ?? existingBookmark?.displayName ?? activeBookmark?.displayName ?? fallbackIdentity
        let bookmark = MumboServerBookmark(
            id: existingBookmark?.id ?? UUID(),
            name: existingBookmark?.name ?? (target.serverURL.host ?? "Mumbo Server"),
            baseURLString: target.canonicalServerURL,
            identity: fallbackIdentity,
            displayName: displayName
        )
        let hasTargetChannel = (target.channelID != nil || target.channelPath != nil)
        await connect(to: bookmark, autoJoinRoot: !hasTargetChannel)
        if hasTargetChannel, isConnectedToServer {
            if let channel = resolveChannel(channelID: target.channelID, channelPath: target.channelPath) {
                await joinChannel(channel)
            } else {
                showToast("Connected, but deep link channel was not found.", type: .error)
            }
        }
    }

    private func applyAudioStateToTransport(
        previousMuted: Bool,
        previousDeafened: Bool
    ) async {
        let targetDeafened = isDeafened || isServerDeafened
        guard case .connected = voiceTransport.connectionState else {
            voiceTransport.setLoopbackOutputMuted(targetDeafened)
            return
        }
        let targetMuted = (targetDeafened || isServerMuted) ? true : isMuted
        var deafenApplied = false
        do {
            try await voiceTransport.setDeafened(targetDeafened)
            deafenApplied = true
            voiceTransport.setLoopbackOutputMuted(targetDeafened)
            if !targetDeafened {
                try await voiceTransport.setMuted(targetMuted)
            }
            syncFromTransport()
        } catch {
            if deafenApplied && targetDeafened != previousDeafened {
                try? await voiceTransport.setDeafened(isServerDeafened ? true : previousDeafened)
            }
            isDeafened = isServerDeafened ? true : previousDeafened
            isMuted = (isDeafened || isServerMuted) ? true : previousMuted
            voiceTransport.setLoopbackOutputMuted(isDeafened)
            syncFromTransport()
            if isDeafened && !isMuted {
                isMuted = true
            }
            showToast("Audio update failed: \(error.localizedDescription)", type: .error)
        }
    }

    private func selfServerModerationFromPresence() -> (muted: Bool, deafened: Bool) {
        guard let localIdentity = effectiveLocalIdentity else { return (false, false) }
        let match: PresenceParticipant? = {
            if let activeChannelID {
                return serverParticipants.first { $0.identity == localIdentity && $0.channelID == activeChannelID }
            }
            return serverParticipants.first { $0.identity == localIdentity }
        }()
        guard let match else { return (false, false) }
        let deafened = match.isServerDeafened
        return (muted: match.isServerMuted || deafened, deafened: deafened)
    }

    private func syncServerModerationFromPresence() {
        let presenceMod = selfServerModerationFromPresence()
        let nextServerDeafened = voiceTransport.isServerDeafened || presenceMod.deafened
        let nextServerMuted = voiceTransport.isServerMuted || presenceMod.muted || nextServerDeafened
        let wasEnforced = isServerMuted || isServerDeafened
        if isServerDeafened != nextServerDeafened {
            isServerDeafened = nextServerDeafened
        }
        if isServerMuted != nextServerMuted {
            isServerMuted = nextServerMuted
        }
        if nextServerDeafened {
            if !isDeafened { isDeafened = true }
            if !isMuted { isMuted = true }
            audioTelemetry.updateLocalAudioLevel(0.0)
        } else if nextServerMuted {
            if !isMuted { isMuted = true }
            audioTelemetry.updateLocalAudioLevel(0.0)
        }
        if (nextServerMuted || nextServerDeafened) && !wasEnforced {
            let enforcedDeafened = isDeafened || nextServerDeafened
            let enforcedMuted = isMuted || nextServerMuted || enforcedDeafened
            Task { [weak self] in
                await self?.applyAudioStateToTransport(
                    previousMuted: enforcedMuted,
                    previousDeafened: enforcedDeafened
                )
            }
        }
    }

    /// High-frequency (~30 Hz) telemetry sync path. Only mutates the leaf-only
    /// `audioTelemetry` store so `MumboSessionStore.objectWillChange` never fires on metering ticks.
    private func syncTelemetryFromTransport() {
        let isLocalMonitorOnly = (audioSessionCoordinator.currentMode == .localMonitor)
        let suppressLocalLevel = !isLocalMonitorOnly && (isMuted || isDeafened || isServerMuted || isServerDeafened || isChannelUplinkPausedForLoopback)
        audioTelemetry.updateLocalAudioLevel(suppressLocalLevel ? Float(0.0) : voiceTransport.localAudioLevel)
        audioTelemetry.updateLocalInputMonitorLevel(voiceTransport.localInputMonitorLevel)
        audioTelemetry.updateLoopbackAudioLevel((isLoopbackActive && !isDeafened) ? voiceTransport.loopbackAudioLevel : Float(0.0))
        if voiceTransport.loopbackTelemetry != nil || loopbackMode == .server {
            audioTelemetry.updateLoopbackTelemetry(voiceTransport.loopbackTelemetry)
        }
        audioTelemetry.updateParticipants(voiceTransport.participants)
    }

    private func syncFromTransport() {
        if isSyncingFromTransport {
            needsResyncFromTransport = true
            return
        }
        isSyncingFromTransport = true
        defer {
            isSyncingFromTransport = false
            needsResyncFromTransport = false
        }
        var passCount = 0
        repeat {
            needsResyncFromTransport = false
            passCount += 1
            performSyncFromTransport()
        } while needsResyncFromTransport && passCount < 4
    }

    private func performSyncFromTransport() {
        if connectionState != voiceTransport.connectionState {
            connectionState = voiceTransport.connectionState
        }
        if mediaPlaneState != voiceTransport.mediaPlaneState {
            mediaPlaneState = voiceTransport.mediaPlaneState
        }
        let nextStructuralParticipants = voiceTransport.participants.map(MumboAudioTelemetryStore.stripTelemetry(from:))
        if !MumboAudioTelemetryStore.structuralParticipantsEqual(liveParticipants, nextStructuralParticipants) {
            liveParticipants = nextStructuralParticipants
        }
        if activeChannelID != nil {
            let currentRemoteIDs = Set(nextStructuralParticipants.filter { !$0.isSelf }.map(\.id))
            if currentRemoteIDs != knownRemoteParticipantIDsForMix {
                let joined = currentRemoteIDs.subtracting(knownRemoteParticipantIDsForMix)
                let left = knownRemoteParticipantIDsForMix.subtracting(currentRemoteIDs)
                knownRemoteParticipantIDsForMix = currentRemoteIDs
                for id in joined.sorted() {
                    audioMixCoordinator.handleRemoteParticipantJoined(id)
                }
                for id in left.sorted() {
                    audioMixCoordinator.handleRemoteParticipantLeft(id)
                }
            }
        }
        let presenceMod = selfServerModerationFromPresence()
        let nextServerDeafened = voiceTransport.isServerDeafened || presenceMod.deafened
        let nextServerMuted = voiceTransport.isServerMuted || presenceMod.muted || nextServerDeafened
        if isServerDeafened != nextServerDeafened {
            isServerDeafened = nextServerDeafened
        }
        if isServerMuted != nextServerMuted {
            isServerMuted = nextServerMuted
        }
        let previousDeafened = isDeafened
        let preservingIntent = isRestoringOrReconnecting
        let nextDeafened: Bool
        let nextMuted: Bool
        if preservingIntent {
            // Do not let transient transport/OS mute callbacks during reconnect clobber saved user intent.
            nextDeafened = savedIntentDeafened || nextServerDeafened
            nextMuted = savedIntentMuted || nextServerMuted || nextDeafened
        } else {
            nextDeafened = voiceTransport.isDeafened || nextServerDeafened
            nextMuted = voiceTransport.isMuted || nextServerMuted || nextDeafened
        }
        if isDeafened != nextDeafened {
            isDeafened = nextDeafened
        }
        if isMuted != nextMuted {
            isMuted = nextMuted
        }
        if isDeafened != previousDeafened {
            voiceTransport.setLoopbackOutputMuted(isDeafened)
        }
        let isLocalMonitorOnly = (audioSessionCoordinator.currentMode == .localMonitor)
        let nextCaptureActive = isLocalMonitorOnly || voiceTransport.isLocalInputCaptureActive
        if isLocalInputCaptureActive != nextCaptureActive {
            isLocalInputCaptureActive = nextCaptureActive
        }
        syncTelemetryFromTransport()
        if inputDevices != voiceTransport.inputDevices {
            inputDevices = voiceTransport.inputDevices
        }
        if outputDevices != voiceTransport.outputDevices {
            outputDevices = voiceTransport.outputDevices
        }
        if selectedInputDeviceID != voiceTransport.selectedInputDeviceID {
            selectedInputDeviceID = voiceTransport.selectedInputDeviceID
        }
        if selectedOutputDeviceID != voiceTransport.selectedOutputDeviceID {
            selectedOutputDeviceID = voiceTransport.selectedOutputDeviceID
        }
        if audioProcessingBackendStatus != voiceTransport.audioProcessingBackendStatus {
            audioProcessingBackendStatus = voiceTransport.audioProcessingBackendStatus
        }
        if selectedInputDeviceChannelCount > 0 {
            preferences.clampInputChannelMapping(forDeviceChannelCount: selectedInputDeviceChannelCount)
        }
        if isRecording != voiceTransport.isRecording {
            isRecording = voiceTransport.isRecording
        }
        syncMediaFromTransport()
        syncE2EEFromTransport()
        if case .disconnected = voiceTransport.connectionState,
           voiceTransport.mediaPlaneState == .disconnected {
            // Retain activeChannelID continuity during an in-flight warm switch so the UI never flashes disconnected.
            if activeChannelID != nil, !channelSwitchTransition.isSwitching {
                resetLiveStageSessionState()
                activeChannelID = nil
            }
            if isRecording {
                isRecording = false
            }
        }
        announceParticipantPresenceDelta()
    }

    private func announceParticipantPresenceDelta() {
        guard case .connected = connectionState, let activeChannelID else {
            previousTTSChannelID = nil
            previousRemoteLiveParticipantIDs = []
            previousRemoteParticipantNames = [:]
            return
        }

        let localIdentity = effectiveLocalIdentity
        let remoteParticipants = liveParticipants.filter { !$0.isSelf && $0.id != localIdentity }
        let currentIDs = Set(remoteParticipants.map(\.id))
        var currentNames: [String: String] = [:]
        currentNames.reserveCapacity(remoteParticipants.count)
        for participant in remoteParticipants {
            let trimmed = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            currentNames[participant.id] = trimmed.isEmpty ? participant.id : trimmed
        }

        if previousTTSChannelID != activeChannelID {
            previousTTSChannelID = activeChannelID
            previousRemoteLiveParticipantIDs = currentIDs
            previousRemoteParticipantNames = currentNames
            return
        }

        let joinedIDs = currentIDs.subtracting(previousRemoteLiveParticipantIDs).sorted()
        let leftIDs = previousRemoteLiveParticipantIDs.subtracting(currentIDs).sorted()

        for id in joinedIDs {
            let name = currentNames[id] ?? id
            ttsAnnouncer.announce(.userJoinedChannel, text: "\(name) joined")
        }
        for id in leftIDs {
            let name = previousRemoteParticipantNames[id] ?? id
            ttsAnnouncer.announce(.userLeftChannel, text: "\(name) left")
        }

        previousRemoteLiveParticipantIDs = currentIDs
        previousRemoteParticipantNames = currentNames
    }

    // MARK: - Secure Credentials, Identity Cache & Logout Revocation

    /// Persists an authenticated session response in platform secure storage (Keychain),
    /// keyed strictly by canonical server URL (`scheme://host[:port][/path]`).
    /// Never writes refresh tokens, access tokens, or passphrases to `UserDefaults` or logs.
    /// On Keychain write failure (e.g. unsigned/ad-hoc dev build returning `-34018`), keeps the
    /// session alive in memory, logs only redacted error status, and surfaces a non-blocking warning toast.
    @discardableResult
    public func saveAuthenticatedSession(
        _ response: AuthSessionResponse,
        forServerURL serverURL: String,
        roles: [String] = []
    ) throws -> MumboResolvedIdentitySummary {
        let stored = try MumboStoredAuthSession(
            serverURL: serverURL,
            response: response,
            roles: roles
        )
        return persistAuthSessionWithWarning(stored).summary
    }

    @discardableResult
    private func persistAuthSessionWithWarning(
        _ stored: MumboStoredAuthSession,
        warnOnFailure: Bool = true
    ) -> (summary: MumboResolvedIdentitySummary, persisted: Bool, error: MumboCredentialStoreError?) {
        do {
            try credentialStore.saveAuthSession(stored)
            let summary = stored.redactedSummary(
                hasStoredCredentials: true,
                isCredentialStoreLocked: false
            )
            identityCache.store(summary)
            activeAuthSession = stored
            resolvedIdentity = summary
            isCredentialStoreLocked = false
            return (summary, true, nil)
        } catch let error as MumboCredentialStoreError {
            let summary = stored.redactedSummary(
                hasStoredCredentials: false,
                isCredentialStoreLocked: error.isTransientLock
            )
            identityCache.store(summary)
            activeAuthSession = stored
            resolvedIdentity = summary
            isCredentialStoreLocked = error.isTransientLock
            let statusLabel: String = {
                switch error {
                case let .storageFailed(status):
                    return "\(status)"
                case .interactionNotAllowed:
                    return "locked"
                case .encodingFailed:
                    return "encoding"
                case .decodingFailed:
                    return "decoding"
                case .invalidServerURL:
                    return "invalid_url"
                }
            }()
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .security,
                message: "Keychain session save failed (status \(statusLabel))."
            )
            if warnOnFailure {
                showToast(
                    "Couldn't save login to Keychain (status \(statusLabel)). You may need to sign in again next launch.",
                    type: .info,
                    cooldownKey: "keychain-write-failed"
                )
            }
            return (summary, false, error)
        } catch {
            let summary = stored.redactedSummary(
                hasStoredCredentials: false,
                isCredentialStoreLocked: false
            )
            identityCache.store(summary)
            activeAuthSession = stored
            resolvedIdentity = summary
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .security,
                message: "Keychain session save failed (status -1)."
            )
            if warnOnFailure {
                showToast(
                    "Couldn't save login to Keychain (status -1). You may need to sign in again next launch.",
                    type: .info,
                    cooldownKey: "keychain-write-failed"
                )
            }
            return (summary, false, .storageFailed(status: -1))
        }
    }

    public func saveAccountPassword(
        _ password: String,
        forServerURL serverURL: String,
        username: String? = nil
    ) throws {
        let canonical = try MumboServerURLNormalizer.credentialScopeKey(baseURLString: serverURL)
        try credentialStore.saveAccountPassword(password, forServerURL: canonical)
        rememberedPasswordServerURLs.insert(canonical)
        let normalizedOwner = username.map(MumboAccountAuthValidation.normalizedUsername) ?? ""
        if !normalizedOwner.isEmpty {
            accountPasswordOwners[canonical] = normalizedOwner
            persistAccountPasswordOwners()
            // Keep UI bookmark state truthful when another username replaces the single-slot password on the same URL.
            var changed = false
            for idx in bookmarks.indices {
                if let bmCanonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bookmarks[idx].baseURLString),
                   bmCanonical == canonical,
                   bookmarks[idx].rememberPassword,
                   MumboAccountAuthValidation.normalizedUsername(bookmarks[idx].savedUsername ?? bookmarks[idx].identity) != normalizedOwner {
                    bookmarks[idx].rememberPassword = false
                    changed = true
                }
            }
            if changed {
                persistBookmarks()
            }
        } else {
            accountPasswordOwners.removeValue(forKey: canonical)
            persistAccountPasswordOwners()
        }
    }

    public func deleteAccountPassword(forServerURL serverURL: String) throws {
        let canonical = try MumboServerURLNormalizer.credentialScopeKey(baseURLString: serverURL)
        try credentialStore.deleteAccountPassword(forServerURL: canonical)
        rememberedPasswordServerURLs.remove(canonical)
        if accountPasswordOwners.removeValue(forKey: canonical) != nil {
            persistAccountPasswordOwners()
        }
    }

    @discardableResult
    public func saveAccountPasswordWithWarning(
        _ password: String,
        forServerURL serverURL: String,
        username: String? = nil
    ) -> Bool {
        do {
            try saveAccountPassword(password, forServerURL: serverURL, username: username)
            return true
        } catch let error as MumboCredentialStoreError {
            let statusLabel: String
            switch error {
            case let .storageFailed(status): statusLabel = "\(status)"
            case .interactionNotAllowed: statusLabel = "locked"
            case .encodingFailed: statusLabel = "encoding"
            case .decodingFailed: statusLabel = "decoding"
            case .invalidServerURL: statusLabel = "invalid_url"
            }
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .security,
                message: "Keychain password save failed (status \(statusLabel))."
            )
            showToast(
                "Couldn't save login to Keychain (status \(statusLabel)). You may need to sign in again next launch.",
                type: .info,
                cooldownKey: "keychain-write-failed"
            )
            return false
        } catch {
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .security,
                message: "Keychain password save failed (status -1)."
            )
            showToast(
                "Couldn't save login to Keychain (status -1). You may need to sign in again next launch.",
                type: .info,
                cooldownKey: "keychain-write-failed"
            )
            return false
        }
    }

    /// Creates an auth session on the connected control plane, persists credentials in Keychain,
    /// immediately re-mints the active channel join token with `Authorization: Bearer <access_token>`,
    /// restarts SSE / rebinds voice transport, and reloads DM conversations & any open DM thread.
    /// Guards every async boundary against server switches and disconnects.
    @discardableResult
    public func authenticateSession(
        request: AuthSessionRequest,
        roles: [String] = [],
        rememberPassword: Bool? = nil
    ) async throws -> MumboResolvedIdentitySummary {
        guard let initialClient = apiClient, let initialBookmark = activeBookmark else {
            throw MumboAPIError.invalidURL("Not connected to a Mumbo server.")
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedBookmarkURL = initialBookmark.baseURLString
        let expectedBaseURL = initialClient.baseURL

        let response = try await initialClient.createAuthSession(request)
        guard sessionScopeGeneration == expectedScope,
              currentServerKey == expectedServerKey,
              activeBookmark?.baseURLString == expectedBookmarkURL,
              apiClient?.baseURL == expectedBaseURL else {
            throw CancellationError()
        }

        let summary = try saveAuthenticatedSession(
            response,
            forServerURL: expectedBookmarkURL,
            roles: roles
        )
        if request.mode == MumboAccountAuthMode.localLogin.rawValue,
           let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: expectedBookmarkURL) {
            if rememberPassword == true, let password = request.password, !password.isEmpty {
                let ownerUser = response.user.username ?? request.username
                saveAccountPasswordWithWarning(password, forServerURL: canonical, username: ownerUser)
                if let idx = bookmarks.firstIndex(where: { $0.id == initialBookmark.id }) {
                    bookmarks[idx].authMode = .account
                    bookmarks[idx].savedUsername = ownerUser ?? bookmarks[idx].savedUsername
                    bookmarks[idx].rememberPassword = true
                    persistBookmarks()
                }
            } else if rememberPassword == false {
                if let idx = bookmarks.firstIndex(where: { $0.id == initialBookmark.id }), bookmarks[idx].rememberPassword {
                    bookmarks[idx].rememberPassword = false
                    persistBookmarks()
                }
                cleanupOrphanedAccountPassword(forServerURL: canonical)
            }
        }
        directMessageRequiresAccount = false

        var reminted = false
        if let activeID = activeChannelID,
           let channel = channels.first(where: { $0.id == activeID }) {
            reminted = await performJoinChannel(
                channel,
                password: nil,
                isUserInitiated: false,
                speculativeAttempt: nil
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  activeBookmark?.baseURLString == expectedBookmarkURL,
                  apiClient?.baseURL == expectedBaseURL else {
                throw CancellationError()
            }
            if !reminted {
                // Never leave a stale Guest join token bound or use it for SSE/DM after signing in.
                await voiceTransport.disconnect()
                guard sessionScopeGeneration == expectedScope,
                      currentServerKey == expectedServerKey,
                      activeBookmark?.baseURLString == expectedBookmarkURL,
                      apiClient?.baseURL == expectedBaseURL else {
                    throw CancellationError()
                }
                activeChannelID = nil
                activeJoinToken = nil
                activeJoinTokenIdentity = nil
                if supportsAuthenticatedEventStream, let currentClient = apiClient {
                    startEventStream(for: currentClient)
                }
                showToast(
                    "Signed in. Rejoin the channel to refresh your channel session.",
                    type: .info
                )
            }
        }

        if reminted, activeJoinToken != nil {
            _ = await refreshDirectConversations()
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  activeBookmark?.baseURLString == expectedBookmarkURL,
                  apiClient?.baseURL == expectedBaseURL else {
                throw CancellationError()
            }
            if let peer = focusedDirectPeerID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !peer.isEmpty {
                _ = await loadDirectMessages(peerIdentity: peer, loadMore: false)
            }
        }
        return summary
    }

    /// Validates the active stored session via `GET /api/v1/auth/me` and hydrates
    /// `activeAuthSession` and `resolvedIdentity` without exposing tokens or downgrading locked sessions.
    /// Guards every async boundary so concurrent logouts or server switches never resurrect cleared sessions.
    @discardableResult
    public func validateAuthenticatedSession(
        serverURL: String? = nil
    ) async -> MumboIdentityResolutionOutcome {
        guard let targetURL = serverURL ?? activeBookmark?.baseURLString ?? resolvedIdentity?.canonicalServerURL else {
            return .none
        }
        let initial = restoreSessionForReconnect(serverURL: targetURL)
        guard case let .resolved(session, summary) = initial else {
            return initial
        }
        guard let initialClient = apiClient, let accessToken = session.accessToken, !accessToken.isEmpty else {
            return .preservedCachedIdentity(summary)
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedCanonicalURL = session.canonicalServerURL
        let expectedAccessToken = accessToken

        func isSameActiveSession() -> Bool {
            sessionScopeGeneration == expectedScope
                && currentServerKey == expectedServerKey
                && activeAuthSession?.canonicalServerURL == expectedCanonicalURL
                && activeAuthSession?.accessToken == expectedAccessToken
        }

        do {
            let me = try await initialClient.fetchAuthMe(accessToken: accessToken)
            guard isSameActiveSession() else {
                return .none
            }
            let updated = MumboStoredAuthSession(
                canonicalServerURL: session.canonicalServerURL,
                user: me.user,
                refreshToken: session.refreshToken,
                refreshExpiresAt: session.refreshExpiresAt,
                accessToken: accessToken,
                accessExpiresAt: me.accessExpiresAt,
                familyID: me.familyID,
                authMethod: me.authMethod,
                roles: session.roles
            )
            let result = persistAuthSessionWithWarning(updated, warnOnFailure: false)
            if let err = result.error, err.isTransientLock {
                identityCache.markCredentialStoreLocked(forServerURL: session.canonicalServerURL, locked: true)
                isCredentialStoreLocked = true
                let lockedSummary = summary.withCredentialStoreLocked(true)
                resolvedIdentity = lockedSummary
                return .deferredKeychainLocked(cachedIdentity: lockedSummary)
            }
            if let err = result.error {
                let statusLabel: String
                if case let .storageFailed(status) = err { statusLabel = "\(status)" } else { statusLabel = "error" }
                showToast(
                    "Couldn't save login to Keychain (status \(statusLabel)). You may need to sign in again next launch.",
                    type: .info,
                    cooldownKey: "keychain-write-failed"
                )
            }
            return .resolved(session: updated, summary: result.summary)
        } catch let error as MumboCredentialStoreError where error.isTransientLock {
            guard isSameActiveSession() else {
                return .none
            }
            identityCache.markCredentialStoreLocked(forServerURL: session.canonicalServerURL, locked: true)
            isCredentialStoreLocked = true
            let lockedSummary = summary.withCredentialStoreLocked(true)
            resolvedIdentity = lockedSummary
            return .deferredKeychainLocked(cachedIdentity: lockedSummary)
        } catch let MumboAPIError.httpError(statusCode, _, _) where statusCode == 401 {
            guard isSameActiveSession() else {
                return .none
            }
            return await refreshAuthenticatedSessionForReconnect(serverURL: session.canonicalServerURL)
        } catch {
            guard isSameActiveSession() else {
                return .none
            }
            return .preservedCachedIdentity(summary)
        }
    }

    /// Stores a server passphrase strictly in platform secure storage scoped by canonical URL.
    public func saveServerPassphrase(_ passphrase: String, forServerURL serverURL: String) throws {
        try credentialStore.saveServerPassphrase(passphrase, forServerURL: serverURL)
    }

    /// Loads a server passphrase from platform secure storage scoped by canonical URL.
    public func loadServerPassphrase(forServerURL serverURL: String) throws -> String? {
        try credentialStore.loadServerPassphrase(forServerURL: serverURL)
    }

    /// Returns the secret-free cached identity summary for `serverURL`, if available.
    public func identitySummary(forServerURL serverURL: String) -> MumboResolvedIdentitySummary? {
        identityCache.summary(forServerURL: serverURL)
    }

    /// Resolves stored credentials for `serverURL` during connect or background reconnect
    /// without ever silently downgrading to anonymous when Keychain is locked.
    @discardableResult
    public func restoreSessionForReconnect(serverURL: String) -> MumboIdentityResolutionOutcome {
        let outcome = identityCache.resolveForReconnect(
            serverURL: serverURL,
            store: credentialStore
        )
        switch outcome {
        case let .resolved(session, summary):
            activeAuthSession = session
            resolvedIdentity = summary
            isCredentialStoreLocked = false
        case let .deferredKeychainLocked(cachedIdentity):
            isCredentialStoreLocked = true
            if let cachedIdentity {
                resolvedIdentity = cachedIdentity
            }
        case let .preservedCachedIdentity(cached):
            isCredentialStoreLocked = false
            resolvedIdentity = cached
        case .none:
            isCredentialStoreLocked = false
        case let .failed(_, cachedIdentity):
            if let cachedIdentity {
                resolvedIdentity = cachedIdentity
            }
        }
        return outcome
    }

    /// Refreshes the stored auth session during background reconnect.
    /// Pauses without downgrading to anonymous if Keychain returns `errSecInteractionNotAllowed`.
    @discardableResult
    public func refreshAuthenticatedSessionForReconnect(
        serverURL: String? = nil
    ) async -> MumboIdentityResolutionOutcome {
        guard let targetURL = serverURL ?? activeBookmark?.baseURLString ?? resolvedIdentity?.canonicalServerURL else {
            return .none
        }
        let initial = restoreSessionForReconnect(serverURL: targetURL)
        guard case let .resolved(session, summary) = initial else {
            if case .deferredKeychainLocked = initial {
                showToast(
                    "Waiting for secure storage to unlock before reconnecting.",
                    type: .info,
                    cooldownKey: "credential-store-locked"
                )
            }
            return initial
        }
        guard let apiClient else {
            return .preservedCachedIdentity(summary)
        }
        do {
            let refreshed = try await apiClient.refreshAuthSession(
                AuthRefreshRequest(refreshToken: session.refreshToken)
            )
            let rotated = try MumboStoredAuthSession(
                serverURL: session.canonicalServerURL,
                response: refreshed,
                roles: session.roles
            )
            let result = persistAuthSessionWithWarning(rotated, warnOnFailure: false)
            if let err = result.error, err.isTransientLock {
                identityCache.markCredentialStoreLocked(forServerURL: session.canonicalServerURL, locked: true)
                isCredentialStoreLocked = true
                let lockedSummary = summary.withCredentialStoreLocked(true)
                resolvedIdentity = lockedSummary
                showToast(
                    "Waiting for secure storage to unlock before reconnecting.",
                    type: .info,
                    cooldownKey: "credential-store-locked"
                )
                return .deferredKeychainLocked(cachedIdentity: lockedSummary)
            }
            if let err = result.error {
                let statusLabel: String
                if case let .storageFailed(status) = err { statusLabel = "\(status)" } else { statusLabel = "error" }
                showToast(
                    "Couldn't save login to Keychain (status \(statusLabel)). You may need to sign in again next launch.",
                    type: .info,
                    cooldownKey: "keychain-write-failed"
                )
            }
            if let updated = activeAuthSession {
                return .resolved(session: updated, summary: result.summary)
            }
            return .preservedCachedIdentity(result.summary)
        } catch let error as MumboCredentialStoreError where error.isTransientLock {
            identityCache.markCredentialStoreLocked(forServerURL: session.canonicalServerURL, locked: true)
            isCredentialStoreLocked = true
            let lockedSummary = summary.withCredentialStoreLocked(true)
            resolvedIdentity = lockedSummary
            showToast(
                "Waiting for secure storage to unlock before reconnecting.",
                type: .info,
                cooldownKey: "credential-store-locked"
            )
            return .deferredKeychainLocked(cachedIdentity: lockedSummary)
        } catch {
            // Preserve the cached resolved identity on transient network or refresh failures.
            return .preservedCachedIdentity(summary)
        }
    }

    /// Revokes the active refresh token on the server (best-effort), wipes platform secure
    /// storage entries for the canonical server URL, clears the in-memory identity cache
    /// and `activeJoinTokenIdentity`, and either re-mints a Guest token (only when
    /// `keepConnectedAsGuest` is `true` on an `optional` server) or disconnects cleanly.
    public func logoutAndClearCredentials(
        forServerURL serverURL: String? = nil,
        includePassphrase: Bool = true,
        keepConnectedAsGuest: Bool = false
    ) async {
        connectGeneration &+= 1
        isLoading = false
        let targetURL = serverURL
            ?? activeAuthSession?.canonicalServerURL
            ?? resolvedIdentity?.canonicalServerURL
            ?? activeBookmark?.baseURLString
        let canonicalTarget = targetURL.flatMap { try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: $0) }

        var accessTokenToRevoke: String?
        var refreshTokenToRevoke: String?
        if let active = activeAuthSession,
           canonicalTarget == nil || active.canonicalServerURL == canonicalTarget {
            accessTokenToRevoke = active.accessToken
            refreshTokenToRevoke = active.refreshToken
        }
        if refreshTokenToRevoke == nil, let canonicalTarget {
            if let stored = try? credentialStore.loadAuthSession(forServerURL: canonicalTarget) {
                accessTokenToRevoke = accessTokenToRevoke ?? stored.accessToken
                refreshTokenToRevoke = stored.refreshToken
            }
        }

        if let apiClient, (refreshTokenToRevoke != nil || accessTokenToRevoke != nil) {
            try? await apiClient.logoutAuthSession(
                accessToken: accessTokenToRevoke,
                refreshToken: refreshTokenToRevoke
            )
        }

        var wipedLocked = false
        if let canonicalTarget {
            do {
                if includePassphrase {
                    try credentialStore.deleteAllSecrets(forServerURL: canonicalTarget)
                } else {
                    try credentialStore.deleteAuthSession(forServerURL: canonicalTarget)
                    try credentialStore.deleteAccountPassword(forServerURL: canonicalTarget)
                }
                rememberedPasswordServerURLs.remove(canonicalTarget)
                if accountPasswordOwners.removeValue(forKey: canonicalTarget) != nil {
                    persistAccountPasswordOwners()
                }
            } catch let error as MumboCredentialStoreError where error.isTransientLock {
                wipedLocked = true
            } catch {
                // Best-effort local wipe; keep logout flow progressing.
            }
            var bookmarksChanged = false
            for idx in bookmarks.indices {
                if let bmCanonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bookmarks[idx].baseURLString),
                   bmCanonical == canonicalTarget,
                   bookmarks[idx].rememberPassword {
                    bookmarks[idx].rememberPassword = false
                    bookmarksChanged = true
                }
            }
            if bookmarksChanged {
                persistBookmarks()
            }
            identityCache.remove(forServerURL: canonicalTarget)
            if activeAuthSession?.canonicalServerURL == canonicalTarget {
                activeAuthSession = nil
            }
            if resolvedIdentity?.canonicalServerURL == canonicalTarget {
                resolvedIdentity = nil
            }
        } else {
            activeAuthSession = nil
            resolvedIdentity = nil
        }

        isCredentialStoreLocked = wipedLocked
        directMessageRequiresAccount = false

        let isTargetingActiveServer: Bool = {
            guard let activeURL = activeBookmark?.baseURLString,
                  let activeCanonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: activeURL) else {
                return canonicalTarget == nil && apiClient != nil
            }
            return canonicalTarget == nil || activeCanonical == canonicalTarget
        }()

        if isTargetingActiveServer {
            activeJoinToken = nil
            activeJoinTokenIdentity = nil

            let canStayAsGuest = keepConnectedAsGuest
                && !wipedLocked
                && isConnectedToServer
                && serverInfo?.normalizedAuthMode == "optional"
                && activeBookmark != nil

            if canStayAsGuest, let bookmark = activeBookmark,
               let activeCanonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bookmark.baseURLString) {
                let guest = MumboResolvedIdentitySummary.guestFallback(
                    canonicalServerURL: activeCanonical,
                    identity: bookmark.identity,
                    displayName: bookmark.displayName
                )
                identityCache.store(guest)
                resolvedIdentity = guest
                if let activeID = activeChannelID,
                   let channel = channels.first(where: { $0.id == activeID }) {
                    // Disconnect the signed-in voice session first so rejoining as Guest cannot warm-switch.
                    await voiceTransport.disconnect()
                    let rejoinedAsGuest = await performJoinChannel(
                        channel,
                        password: nil,
                        isUserInitiated: false,
                        speculativeAttempt: nil
                    )
                    if !rejoinedAsGuest {
                        await voiceTransport.disconnect()
                        activeChannelID = nil
                        activeJoinToken = nil
                        activeJoinTokenIdentity = nil
                    }
                }
            } else {
                stopServerLatencyPolling()
                latencyStore.reset()
                if isConnectedToServer {
                    await disconnectFromServer()
                }
            }
        }
        if wipedLocked {
            showToast("Signed out on server; local credential wipe pending unlock", type: .info)
        } else {
            showToast("Signed out and cleared stored credentials", type: .info)
        }
    }

    private func syncIdentityForConnectedServer(_ bookmark: MumboServerBookmark) {
        guard let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bookmark.baseURLString) else {
            return
        }
        if let existing = activeAuthSession, existing.canonicalServerURL == canonical, !existing.isGuest {
            if let summary = identityCache.summary(forServerURL: canonical) {
                resolvedIdentity = summary
            } else {
                let summary = existing.redactedSummary(
                    hasStoredCredentials: resolvedIdentity?.hasStoredCredentials ?? false,
                    isCredentialStoreLocked: isCredentialStoreLocked
                )
                identityCache.store(summary)
                resolvedIdentity = summary
            }
            return
        }
        if activeAuthSession?.canonicalServerURL != canonical {
            activeAuthSession = nil
        }
        let outcome = restoreSessionForReconnect(serverURL: canonical)
        switch outcome {
        case .resolved, .deferredKeychainLocked, .preservedCachedIdentity:
            break
        case .none:
            let guest = MumboResolvedIdentitySummary.guestFallback(
                canonicalServerURL: canonical,
                identity: bookmark.identity,
                displayName: bookmark.displayName
            )
            identityCache.store(guest)
            resolvedIdentity = guest
        case let .failed(_, cachedIdentity):
            if cachedIdentity == nil {
                resolvedIdentity = MumboResolvedIdentitySummary.guestFallback(
                    canonicalServerURL: canonical,
                    identity: bookmark.identity,
                    displayName: bookmark.displayName
                )
            }
        }
    }

    // MARK: - Bookmarks & Recent Servers Persistence

    public struct BookmarkExportEnvelope: Codable, Equatable, Sendable {
        public static let currentSchemaVersion = 1

        public let schemaVersion: Int
        public let exportedAt: Date?
        public let bookmarks: [MumboServerBookmark]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case exportedAt = "exported_at"
            case bookmarks
        }

        public init(
            schemaVersion: Int = Self.currentSchemaVersion,
            exportedAt: Date? = Date(),
            bookmarks: [MumboServerBookmark]
        ) {
            self.schemaVersion = schemaVersion
            self.exportedAt = exportedAt
            self.bookmarks = bookmarks
        }
    }

    public enum BookmarkImportError: Error, LocalizedError, Equatable, Sendable {
        case invalidJSON
        case unsupportedSchemaVersion(Int)
        case forbiddenSecretField(name: String)
        case invalidBookmarkURL
        case emptyIdentity

        public var errorDescription: String? {
            switch self {
            case .invalidJSON:
                return "Bookmark import file is not valid Mumbo bookmark JSON."
            case let .unsupportedSchemaVersion(version):
                return "Unsupported bookmark schema version (\(version))."
            case let .forbiddenSecretField(name):
                return "Bookmark import rejected: secret field '\(name)' is not allowed."
            case .invalidBookmarkURL:
                return "Bookmark import rejected: contains an invalid server URL or embedded credentials."
            case .emptyIdentity:
                return "Bookmark import rejected: bookmark identity must not be empty."
            }
        }
    }

    public enum BookmarkImportMergeStrategy: Sendable {
        case merge
        case replace
    }

    private static let forbiddenBookmarkJSONKeys: Set<String> = MumboDeepLink.forbiddenQueryParameters

    /// Exports bookmarks as secret-free, schema-versioned JSON (`schema_version: 1`).
    /// Canonicalizes server URLs and rejects embedded credentials.
    public func exportBookmarksJSON() throws -> Data {
        let sanitized = try bookmarks.map { bookmark -> MumboServerBookmark in
            let canonicalURL: String
            do {
                canonicalURL = try MumboServerURLNormalizer.canonicalKey(bookmark.baseURLString)
            } catch {
                throw BookmarkImportError.invalidBookmarkURL
            }
            return MumboServerBookmark(
                id: bookmark.id,
                name: bookmark.name,
                baseURLString: canonicalURL,
                identity: bookmark.identity,
                displayName: bookmark.displayName,
                authMode: bookmark.authMode,
                savedUsername: bookmark.savedUsername,
                rememberPassword: false
            )
        }
        let envelope = BookmarkExportEnvelope(
            schemaVersion: BookmarkExportEnvelope.currentSchemaVersion,
            exportedAt: Date(),
            bookmarks: sanitized
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(envelope)
    }

    /// Imports bookmarks from schema-versioned JSON, rejecting any embedded credentials
    /// or forbidden secret keys without echoing secret values. Returns the number of imported entries.
    @discardableResult
    public func importBookmarksJSON(
        _ data: Data,
        mergeStrategy: BookmarkImportMergeStrategy = .merge
    ) throws -> Int {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let rootDict = rawObject as? [String: Any] else {
            throw BookmarkImportError.invalidJSON
        }
        try Self.rejectForbiddenJSONKeys(in: rawObject)

        guard let versionNumber = rootDict["schema_version"] as? Int else {
            throw BookmarkImportError.invalidJSON
        }
        guard versionNumber == BookmarkExportEnvelope.currentSchemaVersion else {
            throw BookmarkImportError.unsupportedSchemaVersion(versionNumber)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(BookmarkExportEnvelope.self, from: data) else {
            throw BookmarkImportError.invalidJSON
        }

        var validated: [MumboServerBookmark] = []
        validated.reserveCapacity(envelope.bookmarks.count)
        for bookmark in envelope.bookmarks {
            let trimmedIdentity = bookmark.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedIdentity.isEmpty else {
                throw BookmarkImportError.emptyIdentity
            }
            let canonicalURL: String
            do {
                canonicalURL = try MumboServerURLNormalizer.canonicalKey(bookmark.baseURLString)
            } catch {
                throw BookmarkImportError.invalidBookmarkURL
            }
            let trimmedName = bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDisplayName = bookmark.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            validated.append(
                MumboServerBookmark(
                    id: bookmark.id,
                    name: trimmedName.isEmpty ? (URL(string: canonicalURL)?.host ?? "Mumbo Server") : trimmedName,
                    baseURLString: canonicalURL,
                    identity: trimmedIdentity,
                    displayName: trimmedDisplayName.isEmpty ? trimmedIdentity : trimmedDisplayName,
                    authMode: bookmark.authMode,
                    savedUsername: bookmark.savedUsername,
                    rememberPassword: false
                )
            )
        }

        let previousOptedInURLs = Set(bookmarks.filter(\.rememberPassword).map(\.baseURLString))
        switch mergeStrategy {
        case .replace:
            var deduped: [MumboServerBookmark] = []
            for entry in validated {
                let entryKey = "\(entry.identity.lowercased())@\(entry.baseURLString)"
                if let idx = deduped.firstIndex(where: {
                    $0.id == entry.id || "\($0.identity.lowercased())@\($0.baseURLString)" == entryKey
                }) {
                    deduped[idx] = entry
                } else {
                    deduped.append(entry)
                }
            }
            bookmarks = deduped
        case .merge:
            for entry in validated {
                let entryKey = "\(entry.identity.lowercased())@\(entry.baseURLString)"
                if let idx = bookmarks.firstIndex(where: { existing in
                    let existingCanonical = (try? MumboServerURLNormalizer.canonicalKey(existing.baseURLString))
                        ?? existing.baseURLString.lowercased()
                    return existing.id == entry.id
                        || "\(existing.identity.lowercased())@\(existingCanonical)" == entryKey
                }) {
                    bookmarks[idx] = entry
                } else {
                    bookmarks.append(entry)
                }
            }
        }
        persistBookmarks()
        for url in previousOptedInURLs {
            cleanupOrphanedAccountPassword(forServerURL: url)
        }
        return validated.count
    }

    private static func rejectForbiddenJSONKeys(in value: Any) throws {
        if let dict = value as? [String: Any] {
            for (key, nested) in dict {
                let lowerKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if forbiddenBookmarkJSONKeys.contains(lowerKey) {
                    throw BookmarkImportError.forbiddenSecretField(name: lowerKey)
                }
                try rejectForbiddenJSONKeys(in: nested)
            }
        } else if let array = value as? [Any] {
            for item in array {
                try rejectForbiddenJSONKeys(in: item)
            }
        }
    }

    public func addBookmark(_ bookmark: MumboServerBookmark) {
        bookmarks.append(bookmark)
        persistBookmarks()
    }

    public func updateBookmark(_ bookmark: MumboServerBookmark) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        let previous = bookmarks[index]
        bookmarks[index] = bookmark
        persistBookmarks()
        if previous.rememberPassword && (!bookmark.rememberPassword || bookmark.authMode == .guest) {
            cleanupOrphanedAccountPassword(forServerURL: previous.baseURLString)
        }
    }

    public func deleteBookmark(id: UUID) {
        let removed = bookmarks.filter { $0.id == id }
        bookmarks.removeAll { $0.id == id }
        persistBookmarks()
        for bookmark in removed where bookmark.rememberPassword {
            cleanupOrphanedAccountPassword(forServerURL: bookmark.baseURLString)
        }
    }

    private func clearBookmarkRememberPassword(id: UUID, canonicalURL: String, username: String) {
        var changed = false
        for idx in bookmarks.indices {
            guard (try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bookmarks[idx].baseURLString)) == canonicalURL else {
                continue
            }
            let bmUser = MumboAccountAuthValidation.normalizedUsername(bookmarks[idx].savedUsername ?? bookmarks[idx].identity)
            if (bookmarks[idx].id == id || (!username.isEmpty && bmUser == username)), bookmarks[idx].rememberPassword {
                bookmarks[idx].rememberPassword = false
                changed = true
            }
        }
        if changed {
            persistBookmarks()
        }
        cleanupOrphanedAccountPassword(forServerURL: canonicalURL)
    }

    /// Removes `.accountPassword` for `serverURL` only when no remaining bookmark for that canonical URL opts in.
    public func cleanupOrphanedAccountPassword(forServerURL serverURL: String) {
        guard let canonical = try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: serverURL) else {
            return
        }
        let stillOptedIn = bookmarks.contains { bm in
            bm.rememberPassword
                && (try? MumboServerURLNormalizer.credentialScopeKey(baseURLString: bm.baseURLString)) == canonical
        }
        if !stillOptedIn {
            try? deleteAccountPassword(forServerURL: canonical)
        }
    }

    public func deleteRecentServer(id: String) {
        recentServers.removeAll { $0.id == id }
        persistRecentServers()
    }

    private func recordRecentServer(from bookmark: MumboServerBookmark, serverName: String) {
        let entry = MumboRecentServer(
            name: bookmark.name.isEmpty ? serverName : bookmark.name,
            baseURLString: bookmark.baseURLString,
            identity: bookmark.identity,
            displayName: bookmark.displayName,
            lastConnectedAt: Date()
        )
        recentServers.removeAll { $0.id == entry.id }
        recentServers.insert(entry, at: 0)
        if recentServers.count > Self.maxRecentServers {
            recentServers = Array(recentServers.prefix(Self.maxRecentServers))
        }
        persistRecentServers()
    }

    private func persistBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            userDefaults.set(data, forKey: bookmarksStorageKey)
        }
    }

    private static func loadBookmarks(from userDefaults: UserDefaults, key: String) -> [MumboServerBookmark] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([MumboServerBookmark].self, from: data) else {
            return [.localDevDefault]
        }
        return decoded
    }

    private func persistRecentServers() {
        if let data = try? JSONEncoder().encode(recentServers) {
            userDefaults.set(data, forKey: recentServersStorageKey)
        }
    }

    private static func loadRecentServers(from userDefaults: UserDefaults, key: String) -> [MumboRecentServer] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([MumboRecentServer].self, from: data) else {
            return []
        }
        return decoded
    }

    // MARK: - Toast

    public func showToast(
        _ message: String,
        type: MumboToastType = .info,
        cooldownKey: String? = nil,
        actionLabel: String? = nil,
        action: MumboToastAction? = nil
    ) {
        if let cooldownKey, !toastCooldown.shouldEmit(key: cooldownKey, now: Date()) {
            return
        }
        toastDismissTask?.cancel()
        let next = MumboToast(type: type, message: message, actionLabel: actionLabel, action: action)
        toast = next
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(action == nil ? 3500 : 6000))
            guard !Task.isCancelled else { return }
            if self?.toast?.id == next.id {
                self?.toast = nil
            }
        }
    }

    // MARK: - Real-Time Event Stream (SSE) & Presence Polling Fallback

    private func startEventStream(for client: MumboAPIClient) {
        stopEventStream()
        controlStreamGeneration &+= 1
        let expectedControlGen = controlStreamGeneration
        let streamBearerToken = activeJoinToken
        activeEventStreamToken = streamBearerToken
        controlPlaneState = .connecting
        let policy = eventReconnectPolicy
        let factory = eventStreamFactory
        eventStreamTask = Task { [weak self] in
            var attempt = 0
            var needsFallbackRefresh = false

            while !Task.isCancelled {
                guard let self else { break }
                guard self.controlStreamGeneration == expectedControlGen,
                      self.apiClient?.baseURL == client.baseURL else { break }

                if needsFallbackRefresh {
                    await self.refreshChannelsAndPresence(silent: true)
                    if let focusedCh = self.focusedChannelID ?? self.activeChannelID {
                        _ = await self.loadChannelHistory(channelID: focusedCh, loadMore: false)
                    }
                    if self.activeJoinToken != nil {
                        _ = await self.refreshDirectConversations()
                        if let focusedPeer = self.focusedDirectPeerID {
                            _ = await self.loadDirectMessages(peerIdentity: focusedPeer, loadMore: false)
                        }
                    }
                    needsFallbackRefresh = false
                }

                do {
                    let stream = factory(client, self.lastEventID, streamBearerToken)
                    for try await event in stream {
                        guard !Task.isCancelled else { break }
                        guard self.controlStreamGeneration == expectedControlGen,
                              self.apiClient?.baseURL == client.baseURL else { break }
                        attempt = 0
                        if self.controlPlaneState != .connected {
                            self.controlPlaneState = .connected
                        }
                        var isReplayed = false
                        if MumboDirectMessagePolicy.shouldAdvancePublicEventID(event),
                           let eventID = event.id {
                            let cursorBaseline = max(
                                self.lastSeenPublicEventID,
                                self.lastEventID.flatMap(UInt64.init) ?? 0
                            )
                            if eventID <= cursorBaseline {
                                isReplayed = true
                            } else {
                                self.lastSeenPublicEventID = eventID
                            }
                            self.lastEventID = String(eventID)
                        }
                        if event.type == "lag" {
                            await self.refreshChannelsAndPresence(silent: true)
                            if let focusedCh = self.focusedChannelID ?? self.activeChannelID {
                                _ = await self.loadChannelHistory(channelID: focusedCh, loadMore: false)
                            }
                            if self.activeJoinToken != nil {
                                _ = await self.refreshDirectConversations()
                                if let focusedPeer = self.focusedDirectPeerID {
                                    _ = await self.loadDirectMessages(peerIdentity: focusedPeer, loadMore: false)
                                }
                            }
                            continue
                        }
                        await self.applyServerEvent(event, isReplayed: isReplayed)
                    }
                    needsFallbackRefresh = true
                } catch is CancellationError {
                    break
                } catch let MumboAPIError.httpError(statusCode, _, _) where statusCode == 404 {
                    // Older server without GET /api/v1/events; rely on polling fallback cleanly.
                    if self.controlStreamGeneration == expectedControlGen,
                       self.apiClient?.baseURL == client.baseURL {
                        self.controlPlaneState = .disconnected
                    }
                    break
                } catch {
                    needsFallbackRefresh = true
                }

                guard !Task.isCancelled,
                      self.controlStreamGeneration == expectedControlGen,
                      self.apiClient?.baseURL == client.baseURL else { break }
                guard self.preferences.autoReconnectEnabled else {
                    self.controlPlaneState = .disconnected
                    break
                }
                if !self.isNetworkAvailable {
                    // Pause retry budget while offline; never tear down active voice media.
                    self.controlPlaneState = .reconnecting(attempt: attempt, nextRetryAt: nil)
                    await self.waitForNetworkAvailability()
                    continue
                }
                attempt += 1
                if policy.maxAttempts > 0, attempt > policy.maxAttempts {
                    self.controlPlaneState = .disconnected
                    break
                }
                let delaySeconds = policy.delay(forAttempt: attempt, jitterUnit: Double.random(in: 0.0...1.0))
                let nextRetryAt = Date().addingTimeInterval(delaySeconds)
                // Split-brain A safety: control-plane SSE drop NEVER disconnects LiveKit voice media.
                self.controlPlaneState = .reconnecting(attempt: attempt, nextRetryAt: nextRetryAt)
                let delayMs = max(0, Int((delaySeconds * 1000.0).rounded()))
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
            }
        }
    }

    private func stopEventStream() {
        controlStreamGeneration &+= 1
        eventStreamTask?.cancel()
        eventStreamTask = nil
        resumeNetworkWaiters()
    }

    private func applyServerEvent(_ event: MumboServerEvent, isReplayed: Bool = false) async {
        switch event.type {
        case "channel_created", "channel_updated":
            if let channel = event.channel {
                eventSequenceApplied &+= 1
                if let idx = channels.firstIndex(where: { $0.id == channel.id }) {
                    channels[idx] = channel
                } else {
                    channels.append(channel)
                }
            }
        case "channel_deleted":
            let targetID = event.channelID ?? event.channel?.id
            if let targetID, !targetID.isEmpty {
                eventSequenceApplied &+= 1
                channels.removeAll { $0.id == targetID }
                if activeChannelID == targetID {
                    resetLiveStageSessionState()
                    await voiceTransport.disconnect()
                    activeChannelID = nil
                    syncFromTransport()
                }
            }
        case "presence_updated":
            if let participants = event.participants {
                eventSequenceApplied &+= 1
                updateServerParticipants(participants)
                syncServerModerationFromPresence()
                syncPrioritySpeakerOverridesToTransport()
            }
        case "message_created":
            if let message = event.message, message.scope != .direct {
                eventSequenceApplied &+= 1
                let targetChannelID = event.channelID ?? message.channelID ?? activeChannelID ?? "root"
                let converted = MumboChatMessage.fromServerMessage(message, defaultChannelID: targetChannelID)
                upsertChannelMessage(converted, fromHistory: false, isReplayed: isReplayed)
                if !isReplayed, isFocusedChannelEligibleForAutoRead(targetChannelID) {
                    reportLatestReadForFocusedConversationIfEligible(notifyConversationRead: false)
                }
            }
        case "message_updated", "message_edited", "message_deleted":
            if let message = event.message, message.scope != .direct {
                eventSequenceApplied &+= 1
                let targetChannelID = event.channelID ?? message.channelID ?? activeChannelID ?? "root"
                applyUpdatedChannelMessage(message, defaultChannelID: targetChannelID)
            }
        case "direct_message_created":
            guard let message = event.message,
                  let localID = effectiveLocalIdentity,
                  MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(message, localIdentity: localID),
                  let peer = MumboDirectMessagePolicy.peerIdentity(for: message, localIdentity: localID) else {
                return
            }
            eventSequenceApplied &+= 1
            let peerDisplayName = resolvedDirectPeerMetadata(for: peer).displayName
            let converted = MumboChatMessage.fromServerMessage(
                message,
                defaultChannelID: activeChannelID ?? "root",
                recipientName: peerDisplayName
            )
            upsertDirectMessage(converted, peerIdentity: peer, fromHistory: false, isReplayed: isReplayed)
            if !isReplayed, isFocusedDirectPeerEligibleForAutoRead(peer) {
                reportLatestReadForFocusedConversationIfEligible(notifyConversationRead: false)
            }
        case "direct_message_updated", "direct_message_edited", "direct_message_deleted":
            guard let message = event.message,
                  let localID = effectiveLocalIdentity,
                  MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(message, localIdentity: localID),
                  let peer = MumboDirectMessagePolicy.peerIdentity(for: message, localIdentity: localID) else {
                return
            }
            eventSequenceApplied &+= 1
            applyUpdatedDirectMessage(message, peerIdentity: peer)
        case "message_reactions_updated":
            eventSequenceApplied &+= 1
            applyReactionUpdatedEvent(event)
        case "read_cursor_updated":
            eventSequenceApplied &+= 1
            applyReadCursorUpdatedEvent(event)
        case "typing_updated":
            applyTypingUpdatedEvent(event)
        case "live_stream_started", "live_stream_updated", "live_stream_ended":
            applyLiveStreamEvent(event)
        default:
            break
        }
    }

    private func applyReadCursorUpdatedEvent(_ event: MumboServerEvent) {
        guard let payload = event.readCursor else { return }
        if payload.scope == "channel" {
            let channelID = (payload.channelID ?? event.channelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channelID.isEmpty, !payload.identity.isEmpty, !payload.lastReadMessageID.isEmpty else { return }
            let existingUnread = channelReadCursorsByChannel[channelID]?
                .first(where: { $0.identity == payload.identity })?.unreadCount ?? 0
            let cursor = MumboReadCursor(
                identity: payload.identity,
                channelID: channelID,
                lastReadMessageID: payload.lastReadMessageID,
                lastReadSeq: payload.lastReadSeq,
                unreadCount: existingUnread,
                updatedAt: payload.updatedAt,
                displayName: payload.displayName,
                hasAvatar: payload.hasAvatar,
                avatarETag: payload.avatarETag
            )
            mergeChannelReadCursors([cursor], for: channelID)
        } else if payload.scope == "direct" {
            // Fail closed: reject any DM read cursor event unless localIdentity is a participant.
            guard MumboReadReceiptPolicy.isAuthorizedDirectEvent(payload, localIdentity: effectiveLocalIdentity),
                  let localID = effectiveLocalIdentity,
                  let peerField = payload.peerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !peerField.isEmpty else {
                return
            }
            if payload.identity == peerField {
                return
            }
            if payload.identity == localID {
                let existing = directReadCursorsByPeer[peerField]
                let updatedSelf = MumboDirectReadCursor(
                    identity: localID,
                    peerIdentity: peerField,
                    lastReadMessageID: payload.lastReadMessageID,
                    lastReadSeq: payload.lastReadSeq,
                    unreadCount: existing?.unreadCount ?? 0,
                    updatedAt: payload.updatedAt
                )
                applyDirectCursorUpdate(peerIdentity: peerField, selfCursor: updatedSelf, peerCursor: nil)
            } else {
                let receipt = MumboPeerReadReceipt(
                    identity: payload.identity,
                    lastReadMessageID: payload.lastReadMessageID,
                    lastReadSeq: payload.lastReadSeq,
                    updatedAt: payload.updatedAt,
                    displayName: payload.displayName,
                    hasAvatar: payload.hasAvatar,
                    avatarETag: payload.avatarETag
                )
                applyDirectCursorUpdate(peerIdentity: payload.identity, selfCursor: nil, peerCursor: receipt)
            }
        }
    }

    // MARK: - Ephemeral Typing Indicators

    /// Returns currently active, non-expired, non-self, non-ignored typers for a channel,
    /// sorted deterministically via `MumboTypingPolicy.sortParticipants`.
    public func typingParticipants(forChannel channelID: String) -> [TypingParticipant] {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else { return [] }
        let now = typingClock()
        let localID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = (typingParticipantsByChannel[trimmedChannel] ?? []).filter { entry in
            guard entry.expiresAt > now else { return false }
            if let localID, !localID.isEmpty, entry.identity == localID { return false }
            return !shouldSuppressMessage(from: entry.identity)
        }
        return MumboTypingPolicy.sortParticipants(entries)
    }

    /// Returns currently active, non-expired, non-self, non-ignored typers for a 1:1 DM peer,
    /// sorted deterministically via `MumboTypingPolicy.sortParticipants`.
    public func typingParticipants(forDirectPeer peerIdentity: String) -> [TypingParticipant] {
        let peer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty else { return [] }
        let now = typingClock()
        let localID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = (directTypingParticipantsByPeer[peer] ?? []).filter { entry in
            guard entry.expiresAt > now else { return false }
            if let localID, !localID.isEmpty, entry.identity == localID { return false }
            return !shouldSuppressMessage(from: entry.identity)
        }
        return MumboTypingPolicy.sortParticipants(entries)
    }

    /// Drives throttled channel composer typing emission:
    /// immediate `is_typing: true`, `3.0s` heartbeat while active, immediate
    /// `is_typing: false` on stop or `4.0s` idle after the last edit.
    public func reportChannelComposerTyping(channelID: String, isTyping: Bool) {
        let trimmed = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if !isTyping { stopOutboundTyping() }
            return
        }
        handleOutboundTyping(target: .channel(trimmed), isTyping: isTyping)
    }

    /// Drives throttled 1:1 DM composer typing emission with `Cache-Control: no-store`.
    /// Never logs DM peer identities, payloads, or tokens.
    public func reportDirectComposerTyping(peerIdentity: String, isTyping: Bool) {
        let trimmed = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if !isTyping { stopOutboundTyping() }
            return
        }
        handleOutboundTyping(target: .direct(trimmed), isTyping: isTyping)
    }

    /// Immediately cancels outbound typing heartbeat/idle timers and sends
    /// `is_typing: false` if an outbound typing session is currently active.
    public func stopOutboundTyping() {
        guard let target = activeOutboundTypingTarget else { return }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        outboundTypingHeartbeatTask?.cancel()
        outboundTypingHeartbeatTask = nil
        outboundTypingIdleTask?.cancel()
        outboundTypingIdleTask = nil
        outboundTypingTaskGeneration &+= 1
        activeOutboundTypingTarget = nil
        dispatchOutboundTyping(
            target: target,
            isTyping: false,
            expectedScope: expectedScope,
            expectedServerKey: expectedServerKey,
            expectedIdentity: expectedIdentity,
            expectedToken: expectedToken
        )
    }

    private func handleOutboundTyping(target: OutboundTypingTarget, isTyping: Bool) {
        guard isTyping else {
            if activeOutboundTypingTarget == target {
                stopOutboundTyping()
            }
            return
        }
        guard apiClient != nil, activeJoinToken != nil else { return }
        if case let .direct(peer) = target {
            let localID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let localID, !localID.isEmpty, peer == localID {
                return
            }
        }
        if let current = activeOutboundTypingTarget, current != target {
            stopOutboundTyping()
        }

        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken

        if activeOutboundTypingTarget != target {
            activeOutboundTypingTarget = target
            outboundTypingTaskGeneration &+= 1
            let generation = outboundTypingTaskGeneration
            dispatchOutboundTyping(
                target: target,
                isTyping: true,
                expectedScope: expectedScope,
                expectedServerKey: expectedServerKey,
                expectedIdentity: expectedIdentity,
                expectedToken: expectedToken
            )
            let heartbeatInterval = typingHeartbeatInterval
            outboundTypingHeartbeatTask?.cancel()
            outboundTypingHeartbeatTask = Task { [weak self] in
                while !Task.isCancelled {
                    if heartbeatInterval > .zero {
                        try? await Task.sleep(for: heartbeatInterval)
                    } else {
                        break
                    }
                    guard !Task.isCancelled, let self else { return }
                    guard self.outboundTypingTaskGeneration == generation,
                          self.activeOutboundTypingTarget == target,
                          self.sessionScopeGeneration == expectedScope,
                          self.currentServerKey == expectedServerKey,
                          self.effectiveLocalIdentity == expectedIdentity,
                          let token = self.activeJoinToken,
                          token == expectedToken,
                          let apiClient = self.apiClient else {
                        return
                    }
                    await self.performOutboundTypingRequest(
                        target: target,
                        isTyping: true,
                        apiClient: apiClient,
                        bearerToken: token
                    )
                }
            }
        }

        let generation = outboundTypingTaskGeneration
        let idleTimeout = typingIdleTimeout
        outboundTypingIdleTask?.cancel()
        outboundTypingIdleTask = Task { [weak self] in
            if idleTimeout > .zero {
                try? await Task.sleep(for: idleTimeout)
            }
            guard !Task.isCancelled, let self else { return }
            guard self.outboundTypingTaskGeneration == generation,
                  self.activeOutboundTypingTarget == target,
                  self.sessionScopeGeneration == expectedScope,
                  self.currentServerKey == expectedServerKey,
                  self.effectiveLocalIdentity == expectedIdentity else {
                return
            }
            self.stopOutboundTyping()
        }
    }

    private func dispatchOutboundTyping(
        target: OutboundTypingTarget,
        isTyping: Bool,
        expectedScope: UInt64,
        expectedServerKey: String?,
        expectedIdentity: String?,
        expectedToken: String?
    ) {
        guard sessionScopeGeneration == expectedScope,
              currentServerKey == expectedServerKey,
              effectiveLocalIdentity == expectedIdentity,
              let token = activeJoinToken,
              token == expectedToken,
              let apiClient else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.performOutboundTypingRequest(
                target: target,
                isTyping: isTyping,
                apiClient: apiClient,
                bearerToken: token
            )
        }
    }

    private func performOutboundTypingRequest(
        target: OutboundTypingTarget,
        isTyping: Bool,
        apiClient: MumboAPIClient,
        bearerToken: String
    ) async {
        // Best-effort only: never log DM typing state, peer identities, or tokens,
        // and never surface transient typing errors as toasts or block sending.
        switch target {
        case let .channel(channelID):
            _ = try? await apiClient.sendChannelTyping(
                channelID: channelID,
                isTyping: isTyping,
                bearerToken: bearerToken
            )
        case let .direct(peerIdentity):
            _ = try? await apiClient.sendDirectTyping(
                peerIdentity: peerIdentity,
                isTyping: isTyping,
                bearerToken: bearerToken
            )
        }
    }

    private func applyTypingUpdatedEvent(_ event: MumboServerEvent) {
        // Strictly ephemeral with zero logging (especially zero DM peer/name/payload logging).
        guard let payload = event.typing else { return }
        let senderID = payload.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !senderID.isEmpty else { return }
        let localID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !localID.isEmpty && senderID == localID {
            return
        }

        let now = typingClock()

        if payload.scope == "channel" {
            let channelID = (payload.channelID ?? event.channelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channelID.isEmpty else { return }
            if !payload.isTyping {
                clearTypingParticipant(channelID: channelID, identity: senderID)
                return
            }
            if let rawExpiry = MumboReadReceiptPolicy.nonEmptyTrimmed(payload.expiresAt),
               let parsedExpiry = MumboChatMessage.parseISO8601Date(rawExpiry),
               parsedExpiry <= now {
                clearTypingParticipant(channelID: channelID, identity: senderID)
                return
            }
            guard !shouldSuppressMessage(from: senderID) else { return }

            let ttl = MumboTypingPolicy.clampedTTL(expiresAt: payload.expiresAt, now: now)
            let expiresAt = now.addingTimeInterval(ttl)
            let updatedAt = MumboChatMessage.parseISO8601Date(payload.updatedAt) ?? now
            let historyNames = MumboReadReceiptPolicy.historySenderNames(from: chatMessagesByChannel[channelID] ?? [])
            let displayName = MumboTypingPolicy.resolveDisplayName(
                identity: senderID,
                payloadDisplayName: payload.displayName,
                socialPreferences: participantSocialPreferences,
                userProfilesByID: userProfilesByID,
                presenceParticipants: serverParticipants,
                channelParticipants: participantsByChannel[channelID] ?? [],
                historySenderNames: historyNames
            )
            let existing = typingParticipantsByChannel[channelID]?.first(where: { $0.identity == senderID })
            let profile = userProfilesByID[senderID]
            let avatarMeta = MumboReadReceiptPolicy.mergedMetadata(
                existingDisplayName: existing?.displayName ?? profile?.displayName,
                existingHasAvatar: existing?.hasAvatar ?? profile?.hasAvatar,
                existingAvatarETag: existing?.avatarETag ?? profile?.avatarETag ?? avatarVersionsByID[senderID],
                incomingDisplayName: payload.displayName,
                incomingHasAvatar: payload.hasAvatar,
                incomingAvatarETag: payload.avatarETag
            )
            let participant = TypingParticipant(
                identity: senderID,
                displayName: displayName,
                hasAvatar: avatarMeta.hasAvatar,
                avatarETag: avatarMeta.avatarETag,
                expiresAt: expiresAt,
                updatedAt: updatedAt
            )
            var list = (typingParticipantsByChannel[channelID] ?? []).filter {
                $0.identity != senderID && $0.expiresAt > now && !shouldSuppressMessage(from: $0.identity)
            }
            list.append(participant)
            typingParticipantsByChannel[channelID] = MumboTypingPolicy.sortParticipants(list)
            scheduleTypingExpiry(for: .channel(channelID: channelID, identity: senderID), ttl: ttl)
        } else if payload.scope == "direct" {
            // Fail closed: reject any DM typing event unless localIdentity is an authorized participant.
            guard MumboTypingPolicy.isAuthorizedDirectTypingEvent(payload, localIdentity: localID) else {
                return
            }
            if !payload.isTyping {
                clearDirectTypingParticipant(peerIdentity: senderID, identity: senderID)
                return
            }
            if let rawExpiry = MumboReadReceiptPolicy.nonEmptyTrimmed(payload.expiresAt),
               let parsedExpiry = MumboChatMessage.parseISO8601Date(rawExpiry),
               parsedExpiry <= now {
                clearDirectTypingParticipant(peerIdentity: senderID, identity: senderID)
                return
            }
            guard !shouldSuppressMessage(from: senderID) else { return }

            let ttl = MumboTypingPolicy.clampedTTL(expiresAt: payload.expiresAt, now: now)
            let expiresAt = now.addingTimeInterval(ttl)
            let updatedAt = MumboChatMessage.parseISO8601Date(payload.updatedAt) ?? now
            let historyNames = MumboReadReceiptPolicy.historySenderNames(from: directMessagesByPeer[senderID] ?? [])
            let allChannelParticipants = participantsByChannel.values.flatMap { $0 }
            let displayName = MumboTypingPolicy.resolveDisplayName(
                identity: senderID,
                payloadDisplayName: payload.displayName,
                socialPreferences: participantSocialPreferences,
                userProfilesByID: userProfilesByID,
                presenceParticipants: serverParticipants,
                channelParticipants: allChannelParticipants,
                historySenderNames: historyNames
            )
            let existing = directTypingParticipantsByPeer[senderID]?.first(where: { $0.identity == senderID })
            let fallbackMeta = resolvedDirectPeerMetadata(for: senderID)
            let avatarMeta = MumboReadReceiptPolicy.mergedMetadata(
                existingDisplayName: existing?.displayName ?? fallbackMeta.displayName,
                existingHasAvatar: existing?.hasAvatar ?? fallbackMeta.hasAvatar,
                existingAvatarETag: existing?.avatarETag ?? fallbackMeta.avatarETag,
                incomingDisplayName: payload.displayName,
                incomingHasAvatar: payload.hasAvatar,
                incomingAvatarETag: payload.avatarETag
            )
            let participant = TypingParticipant(
                identity: senderID,
                displayName: displayName,
                hasAvatar: avatarMeta.hasAvatar,
                avatarETag: avatarMeta.avatarETag,
                expiresAt: expiresAt,
                updatedAt: updatedAt
            )
            var list = (directTypingParticipantsByPeer[senderID] ?? []).filter {
                $0.identity != senderID && $0.expiresAt > now && !shouldSuppressMessage(from: $0.identity)
            }
            list.append(participant)
            directTypingParticipantsByPeer[senderID] = MumboTypingPolicy.sortParticipants(list)
            scheduleTypingExpiry(for: .direct(peerIdentity: senderID, identity: senderID), ttl: ttl)
        }
    }

    private func scheduleTypingExpiry(for key: TypingBucketKey, ttl: TimeInterval) {
        typingExpiryTasks[key]?.cancel()
        let taskID = UUID()
        typingExpiryTaskIDs[key] = taskID
        let expectedScope = sessionScopeGeneration
        let sleepMillis = max(1, Int64((ttl * 1000.0).rounded()))
        typingExpiryTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(sleepMillis))
            guard !Task.isCancelled, let self else { return }
            guard self.sessionScopeGeneration == expectedScope,
                  self.typingExpiryTaskIDs[key] == taskID else {
                return
            }
            self.removeTypingEntry(for: key)
        }
    }

    private func clearTypingParticipant(channelID: String, identity: String) {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty, !trimmedID.isEmpty else { return }
        removeTypingEntry(for: .channel(channelID: trimmedChannel, identity: trimmedID))
    }

    private func clearDirectTypingParticipant(peerIdentity: String, identity: String) {
        let trimmedPeer = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPeer.isEmpty, !trimmedID.isEmpty else { return }
        removeTypingEntry(for: .direct(peerIdentity: trimmedPeer, identity: trimmedID))
    }

    private func pruneTypingParticipant(identity: String) {
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        for channelID in Array(typingParticipantsByChannel.keys) {
            removeTypingEntry(for: .channel(channelID: channelID, identity: trimmedID))
        }
        for peerID in Array(directTypingParticipantsByPeer.keys) {
            removeTypingEntry(for: .direct(peerIdentity: peerID, identity: trimmedID))
        }
    }

    private func removeTypingEntry(for key: TypingBucketKey) {
        typingExpiryTasks[key]?.cancel()
        typingExpiryTasks.removeValue(forKey: key)
        typingExpiryTaskIDs.removeValue(forKey: key)
        switch key {
        case let .channel(channelID, identity):
            guard var list = typingParticipantsByChannel[channelID] else { return }
            let before = list.count
            list.removeAll { $0.identity == identity }
            if list.count != before {
                if list.isEmpty {
                    typingParticipantsByChannel.removeValue(forKey: channelID)
                } else {
                    typingParticipantsByChannel[channelID] = list
                }
            }
        case let .direct(peerIdentity, identity):
            guard var list = directTypingParticipantsByPeer[peerIdentity] else { return }
            let before = list.count
            list.removeAll { $0.identity == identity }
            if list.count != before {
                if list.isEmpty {
                    directTypingParticipantsByPeer.removeValue(forKey: peerIdentity)
                } else {
                    directTypingParticipantsByPeer[peerIdentity] = list
                }
            }
        }
    }

    private func clearAllTypingState() {
        for task in typingExpiryTasks.values { task.cancel() }
        typingExpiryTasks = [:]
        typingExpiryTaskIDs = [:]
        typingParticipantsByChannel = [:]
        directTypingParticipantsByPeer = [:]
        outboundTypingHeartbeatTask?.cancel()
        outboundTypingHeartbeatTask = nil
        outboundTypingIdleTask?.cancel()
        outboundTypingIdleTask = nil
        outboundTypingTaskGeneration &+= 1
        activeOutboundTypingTarget = nil
    }

    private func startPresencePolling() {
        stopPresencePolling()
        let interval = presencePollInterval
        presencePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                guard let client = self.apiClient else { break }
                if let fetched = try? await client.fetchPresence() {
                    self.updateServerParticipants(fetched)
                    self.syncServerModerationFromPresence()
                    self.syncPrioritySpeakerOverridesToTransport()
                }
            }
        }
    }

    private func stopPresencePolling() {
        presencePollTask?.cancel()
        presencePollTask = nil
    }

    private func startServerLatencyPolling(immediateFirstProbe: Bool = false) {
        stopServerLatencyPolling()
        guard isApplicationActive, let client = apiClient else { return }
        let generation = serverLatencyPollGeneration
        let scopeGeneration = sessionScopeGeneration
        let interval = serverLatencyPollInterval
        let expectedBaseURL = client.baseURL
        let expectedBookmarkID = activeBookmark?.id
        let urlKey = (try? MumboServerURLNormalizer.canonicalKey(for: expectedBaseURL)) ?? expectedBaseURL.absoluteString

        serverLatencyPollTask = Task { [weak self] in
            var shouldSleepFirst = !immediateFirstProbe
            while !Task.isCancelled {
                if shouldSleepFirst {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        return
                    }
                }
                shouldSleepFirst = true
                guard !Task.isCancelled else { return }

                let pingGeneration = await MainActor.run { () -> (Bool, UInt64?) in
                    guard let self,
                          self.serverLatencyPollGeneration == generation,
                          self.sessionScopeGeneration == scopeGeneration,
                          self.isApplicationActive,
                          self.apiClient?.baseURL == expectedBaseURL else {
                        return (false, nil)
                    }
                    let pingGen = expectedBookmarkID.flatMap { bookmarkID -> UInt64? in
                        guard self.activeBookmark?.id == bookmarkID else { return nil }
                        return self.latencyStore.beginPing(for: bookmarkID, urlKey: urlKey)
                    }
                    return (true, pingGen)
                }
                guard pingGeneration.0 else { return }

                // Reuse the session's persistent `apiClient` (keep-alive `URLSession`);
                // never allocate a `URLSession` per tick.
                let outcome: Result<MumboHealthProbeResult, Error>
                do {
                    outcome = .success(try await client.probeHealthz())
                } catch {
                    outcome = .failure(error)
                }

                guard !Task.isCancelled else { return }

                let shouldContinue = await MainActor.run { () -> Bool in
                    guard let self else { return false }
                    guard self.serverLatencyPollGeneration == generation,
                          self.sessionScopeGeneration == scopeGeneration,
                          self.isApplicationActive,
                          self.apiClient?.baseURL == expectedBaseURL else {
                        return false
                    }
                    switch outcome {
                    case let .success(health):
                        if let bookmarkID = expectedBookmarkID,
                           let pingGen = pingGeneration.1,
                           self.activeBookmark?.id == bookmarkID {
                            guard self.latencyStore.completePing(
                                id: bookmarkID,
                                generation: pingGen,
                                latencyMs: health.rttMs,
                                urlKey: urlKey
                            ) else {
                                return true
                            }
                        }
                        self.latencyStore.setServerLatencyMs(health.rttMs)
                    case let .failure(error):
                        if error is CancellationError || (error as? URLError)?.code == .cancelled {
                            return false
                        }
                        if let bookmarkID = expectedBookmarkID,
                           let pingGen = pingGeneration.1,
                           self.activeBookmark?.id == bookmarkID {
                            guard self.latencyStore.failPing(
                                id: bookmarkID,
                                generation: pingGen,
                                urlKey: urlKey
                            ) else {
                                return true
                            }
                        }
                        self.latencyStore.setServerLatencyMs(nil)
                    }
                    return true
                }
                if !shouldContinue { return }
            }
        }
    }

    private func stopServerLatencyPolling() {
        serverLatencyPollGeneration &+= 1
        serverLatencyPollTask?.cancel()
        serverLatencyPollTask = nil
    }

    // MARK: - Moderation, Bans, Registered Users & Channel Role/ACL

    private static func redactedAdminAuthErrorMessage(for error: Error) -> String {
        guard case let MumboAPIError.httpError(statusCode, _, _) = error else {
            return "Operator authentication failed. Check server connectivity and try again."
        }
        if statusCode == 404 {
            return MumboAccountAuthCopy.adminAPINotFoundMessage
        }
        if statusCode == 401 || statusCode == 403 {
            return "Operator token was rejected (HTTP \(statusCode))."
        }
        return "Operator authentication failed (HTTP \(statusCode))."
    }

    /// Authenticates an operator session against `/api/v1/admin/auth/login` (cookie + CSRF)
    /// or falls back to bearer authentication via `/api/v1/admin/auth/me` (never on HTTP `404`).
    /// Pre-flights `serverInfo?.adminAPIAvailable == false` without performing network I/O.
    /// Credentials are kept strictly in memory and cleared on disconnect or sign-out.
    @discardableResult
    public func authenticateAdmin(token: String) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        if serverInfo?.adminAPIAvailable == false {
            moderationError = MumboAccountAuthCopy.adminAPIUnavailableMessage
            return false
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            moderationError = "Operator token cannot be empty."
            return false
        }
        do {
            let session = try await apiClient.adminLogin(token: trimmed)
            adminSession = session
            adminBearerToken = nil
            moderationError = nil
            showToast("Signed in as \(session.role.displayName)", type: .success)
            return true
        } catch let MumboAPIError.httpError(statusCode, _, _) where statusCode == 404 {
            moderationError = MumboAccountAuthCopy.adminAPINotFoundMessage
            return false
        } catch {
            do {
                let session = try await apiClient.adminSessionMe(bearerToken: trimmed)
                adminSession = session
                adminBearerToken = trimmed
                moderationError = nil
                showToast("Signed in as \(session.role.displayName)", type: .success)
                return true
            } catch let fallbackError {
                moderationError = Self.redactedAdminAuthErrorMessage(for: fallbackError)
                return false
            }
        }
    }

    public func logoutAdmin() async {
        let client = apiClient
        let bearer = adminBearerToken
        let csrf = adminSession?.csrfToken
        adminSession = nil
        adminBearerToken = nil
        moveTargetParticipant = nil
        adminBans = []
        registeredUsers = []
        registeredUsersTotal = 0
        rbacRoles = []
        moderationError = nil
        if let client {
            try? await client.adminLogout(bearerToken: bearer, csrfToken: csrf)
        }
        showToast("Operator session signed out", type: .info)
    }

    /// Resolves the LiveKit room name for a participant's current channel.
    public func roomName(for participant: MumboParticipant) -> String? {
        if let match = channels.first(where: { $0.id == participant.channelID }) {
            return match.roomName
        }
        if let activeID = activeChannelID, let match = channels.first(where: { $0.id == activeID }) {
            return match.roomName
        }
        return nil
    }

    public func beginMoveParticipant(_ participant: MumboParticipant) {
        moveTargetParticipant = participant
    }

    public func cancelMoveParticipant() {
        moveTargetParticipant = nil
    }

    public func cancelPendingMovePassword() {
        pendingMovePasswordPrompt = nil
    }

    @discardableResult
    public func submitPendingMovePassword(_ password: String) async -> Bool {
        guard let prompt = pendingMovePasswordPrompt else { return false }
        return await moveParticipant(
            prompt.participant,
            to: prompt.targetChannel,
            reason: prompt.reason,
            password: password
        )
    }

    /// Returns whether the local user is allowed to move `participant` from `sourceChannelID`
    /// to `targetChannelID`.
    /// - Moving self is always allowed (unless `targetChannelID` matches the source channel).
    /// - Moving another user requires either `canModerateParticipants` (admin fallback) or
    ///   holding the `move` ACL permission on **both** the source and target channels.
    public func canMoveParticipant(
        _ participant: MumboParticipant,
        sourceChannelID: String? = nil,
        targetChannelID: String? = nil
    ) -> Bool {
        let resolvedSourceID = sourceChannelID ?? participant.channelID
        if let targetChannelID, targetChannelID == resolvedSourceID {
            return false
        }
        if participant.isSelf {
            return true
        }
        if canModerateParticipants {
            return true
        }
        guard let sourceChannel = channels.first(where: { $0.id == resolvedSourceID }),
              sourceChannel.myPermissions?.move == true else {
            return false
        }
        if let targetChannelID {
            guard let targetChannel = channels.first(where: { $0.id == targetChannelID }),
                  targetChannel.myPermissions?.move == true else {
                return false
            }
            return true
        }
        return channels.contains { $0.id != resolvedSourceID && $0.myPermissions?.move == true }
    }

    /// Returns whether moving `participant` to any destination channel is currently possible.
    public func canMoveAnyParticipant(in participantChannelID: String? = nil) -> Bool {
        if canModerateParticipants {
            return true
        }
        if let participantChannelID {
            guard let source = channels.first(where: { $0.id == participantChannelID }),
                  source.myPermissions?.move == true else {
                return false
            }
            return channels.contains { $0.id != participantChannelID && $0.myPermissions?.move == true }
        }
        return channels.filter { $0.myPermissions?.move == true }.count >= 2
    }

    /// Formats an API error from `POST /api/v1/channels/{id}/participants/{identity}/move`
    /// without exposing sensitive credentials or passwords.
    public static func describeMoveError(_ error: Error) -> String {
        guard case let MumboAPIError.httpError(statusCode, code, message) = error else {
            return "Move failed: \(error.localizedDescription)"
        }
        switch (statusCode, code) {
        case (400, "invalid_channel_id"):
            return "Invalid source or target channel."
        case (400, "invalid_identity"):
            return "Invalid participant identity."
        case (400, "invalid_reason"):
            return "Move reason must be 256 characters or fewer."
        case (400, "invalid_request"):
            return message.isEmpty ? "Invalid move request." : message
        case (401, "unauthorized"):
            return "Your voice session expired. Rejoin a channel and try again."
        case (403, "move_permission_denied"):
            return "You need Move permission on both the source and target channels."
        case (403, "permission_denied"):
            return "That participant does not have permission to enter the target channel."
        case (403, "user_deactivated"):
            return "That account is deactivated and cannot be moved."
        case (403, "channel_password_required"):
            return "Target channel requires a password."
        case (403, "invalid_channel_password"):
            return "Incorrect target channel password."
        case (403, "forbidden"):
            return message.isEmpty ? "Move forbidden." : message
        case (404, "channel_not_found"):
            return "Target channel was not found."
        case (404, "participant_not_found"):
            return "Participant is no longer in the source channel."
        case (409, "channel_full"):
            return "Target channel is full."
        case (409, "rpc_switch_rejected"):
            return "The participant's client rejected the channel switch."
        case (429, "rate_limited"):
            return "Too many move requests. Please wait a moment and try again."
        case (501, "livekit_rpc_unsupported"):
            return "Server does not support moving participants in this mode."
        case (502, "livekit_error"):
            return "Media server error while moving participant."
        case (503, "auth_unavailable"), (503, "livekit_unavailable"):
            return "Server is temporarily unavailable. Please try again."
        case (504, "rpc_timeout"):
            return "Move timed out waiting for the participant's client."
        default:
            return message.isEmpty ? "Move failed (HTTP \(statusCode): \(code))." : message
        }
    }

    /// Moves `participant` to `targetChannel`.
    /// - For self (`participant.isSelf`), delegates directly to `joinChannel`.
    /// - For other participants, calls `POST /api/v1/channels/{id}/participants/{identity}/move`
    ///   with `Authorization: Bearer <activeJoinToken>` and validates
    ///   `(sessionScopeGeneration, currentServerKey, effectiveLocalIdentity, activeJoinToken)`
    ///   before updating any local state. Never logs passwords or tokens.
    @discardableResult
    public func moveParticipant(
        _ participant: MumboParticipant,
        to targetChannel: MumboChannel,
        reason: String? = nil,
        password: String? = nil
    ) async -> Bool {
        guard participant.channelID != targetChannel.id else {
            return false
        }
        if participant.isSelf {
            await joinChannel(targetChannel, password: password, isUserInitiated: true)
            return activeChannelID == targetChannel.id
        }
        guard let apiClient else {
            moderationError = "Not connected to a server."
            showToast("Not connected to a server.", type: .error)
            return false
        }
        guard let token = activeJoinToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            if canModerateParticipants {
                return await moderateMoveParticipant(participant, to: targetChannel, reason: reason)
            }
            let message = "Join a voice channel before moving participants."
            moderationError = message
            showToast(message, type: .error)
            return false
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        let sourceChannelID = participant.channelID
        do {
            _ = try await apiClient.moveChannelParticipant(
                sourceChannelID: sourceChannelID,
                identity: participant.id,
                targetChannelID: targetChannel.id,
                reason: reason,
                password: password,
                bearerToken: token
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            if pendingMovePasswordPrompt?.participant.id == participant.id &&
                pendingMovePasswordPrompt?.targetChannel.id == targetChannel.id {
                pendingMovePasswordPrompt = nil
            }
            moderationError = nil
            await refreshChannelsAndPresence()
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            showToast("Moved \(participant.displayName) to \(targetChannel.name)", type: .success)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            if case let MumboAPIError.httpError(statusCode, code, _) = error,
               statusCode == 403,
               code == "move_permission_denied",
               canModerateParticipants {
                return await moderateMoveParticipant(participant, to: targetChannel, reason: reason)
            }
            if case let MumboAPIError.httpError(statusCode, code, _) = error,
               statusCode == 403,
               (code == "channel_password_required" || code == "invalid_channel_password") {
                let isRetry = (code == "invalid_channel_password")
                let promptError = isRetry ? "Incorrect target channel password. Please try again." : nil
                pendingMovePasswordPrompt = PendingChannelMovePasswordPrompt(
                    participant: participant,
                    targetChannel: targetChannel,
                    reason: reason,
                    errorMessage: promptError,
                    isRetry: isRetry
                )
                moderationError = promptError ?? "Target channel requires a password."
                return false
            }
            let message = Self.describeMoveError(error)
            moderationError = message
            showToast(message, type: .error)
            return false
        }
    }

    @discardableResult
    public func confirmMoveParticipant(
        to targetChannel: MumboChannel,
        reason: String? = nil
    ) async -> Bool {
        guard let participant = moveTargetParticipant else { return false }
        moveTargetParticipant = nil
        if participant.isSelf {
            return await moveParticipant(participant, to: targetChannel, reason: reason)
        }
        if let token = activeJoinToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return await moveParticipant(participant, to: targetChannel, reason: reason)
        }
        return await moderateMoveParticipant(participant, to: targetChannel, reason: reason)
    }

    @discardableResult
    public func moderateMoveParticipant(
        _ participant: MumboParticipant,
        to targetChannel: MumboChannel,
        reason: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        guard participant.channelID != targetChannel.id else {
            return true
        }
        guard let roomName = roomName(for: participant) else {
            moderationError = "Unable to resolve participant's current room."
            return false
        }
        let expectedScope = sessionScopeGeneration
        let expectedServerKey = currentServerKey
        let expectedIdentity = effectiveLocalIdentity
        let expectedToken = activeJoinToken
        do {
            _ = try await apiClient.adminMoveParticipant(
                roomName: roomName,
                identity: participant.id,
                targetChannelID: targetChannel.id,
                reason: reason,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            await refreshChannelsAndPresence()
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            showToast("Moved \(participant.displayName) to \(targetChannel.name)", type: .success)
            return true
        } catch {
            guard sessionScopeGeneration == expectedScope,
                  currentServerKey == expectedServerKey,
                  effectiveLocalIdentity == expectedIdentity,
                  activeJoinToken == expectedToken else {
                return false
            }
            moderationError = "Move failed: \(error.localizedDescription)"
            showToast("Failed to move \(participant.displayName)", type: .error)
            return false
        }
    }

    @discardableResult
    public func moderateSetServerMuted(
        _ participant: MumboParticipant,
        muted: Bool,
        reason: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        guard let roomName = roomName(for: participant) else {
            moderationError = "Unable to resolve participant's current room."
            return false
        }
        do {
            _ = try await apiClient.adminMuteParticipant(
                roomName: roomName,
                identity: participant.id,
                muted: muted,
                reason: reason,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            await refreshChannelsAndPresence()
            showToast(
                muted ? "Server-muted \(participant.displayName)" : "Removed server mute for \(participant.displayName)",
                type: .success
            )
            return true
        } catch {
            moderationError = "Server mute failed: \(error.localizedDescription)"
            showToast("Failed to update server mute", type: .error)
            return false
        }
    }

    @discardableResult
    public func moderateSetServerDeafened(
        _ participant: MumboParticipant,
        deafened: Bool,
        reason: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        guard let roomName = roomName(for: participant) else {
            moderationError = "Unable to resolve participant's current room."
            return false
        }
        do {
            let response = try await apiClient.adminDeafenParticipant(
                roomName: roomName,
                identity: participant.id,
                deafened: deafened,
                reason: reason,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            await refreshChannelsAndPresence()
            if deafened {
                showToast("Server-deafened \(participant.displayName)", type: .success)
            } else if response.wasMutedBeforeDeafen == true || response.muted == true {
                showToast("Undeafened \(participant.displayName) (server mute preserved)", type: .info)
            } else {
                showToast("Removed server deafen for \(participant.displayName)", type: .success)
            }
            return true
        } catch {
            moderationError = "Server deafen failed: \(error.localizedDescription)"
            showToast("Failed to update server deafen", type: .error)
            return false
        }
    }

    @discardableResult
    public func moderateSetPrioritySpeaker(
        _ participant: MumboParticipant,
        enabled: Bool
    ) async -> Bool {
        moderatorPrioritySpeakerOverrides[participant.id] = enabled
        syncPrioritySpeakerOverridesToTransport()
        showToast(
            enabled ? "Granted Priority Speaker to \(participant.displayName)" : "Removed Priority Speaker from \(participant.displayName)",
            type: .info
        )
        return true
    }

    @discardableResult
    public func moderateKickParticipant(
        _ participant: MumboParticipant,
        reason: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        guard let roomName = roomName(for: participant) else {
            moderationError = "Unable to resolve participant's current room."
            return false
        }
        do {
            _ = try await apiClient.adminKickParticipant(
                roomName: roomName,
                identity: participant.id,
                reason: reason,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            await refreshChannelsAndPresence()
            showToast("Kicked \(participant.displayName)", type: .success)
            return true
        } catch {
            moderationError = "Kick failed: \(error.localizedDescription)"
            showToast("Failed to kick \(participant.displayName)", type: .error)
            return false
        }
    }

    @discardableResult
    public func moderateBanParticipant(
        _ participant: MumboParticipant,
        reason: String?,
        expiresAt: String?,
        disconnectActive: Bool = true
    ) async -> Bool {
        let result = await createBan(
            identity: participant.id,
            ipCIDR: nil,
            reason: reason ?? "",
            expiresAt: expiresAt,
            disconnectActive: disconnectActive
        )
        switch result {
        case .success:
            await refreshChannelsAndPresence()
            showToast("Banned \(participant.displayName)", type: .success)
            return true
        case let .failure(err):
            moderationError = err.localizedDescription
            showToast("Failed to ban \(participant.displayName)", type: .error)
            return false
        }
    }

    @discardableResult
    public func moderateResetUserBio(
        userID: String,
        displayName: String? = nil,
        reason: String? = nil
    ) async -> Bool {
        guard let apiClient else {
            moderationError = "Not connected to a server."
            return false
        }
        do {
            _ = try await apiClient.adminResetUserBio(
                userID: userID,
                reason: reason,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            let label = displayName ?? userID
            showToast("Reset bio for \(label)", type: .success)
            return true
        } catch {
            moderationError = "Reset bio failed: \(error.localizedDescription)"
            showToast("Failed to reset user bio", type: .error)
            return false
        }
    }

    // MARK: - Ban Management

    public func refreshBans(includeExpired: Bool = false) async {
        guard let apiClient else { return }
        isLoadingBans = true
        defer { isLoadingBans = false }
        do {
            adminBans = try await apiClient.adminListBans(
                includeExpired: includeExpired,
                bearerToken: adminBearerToken
            )
        } catch {
            moderationError = "Failed to load bans: \(error.localizedDescription)"
        }
    }

    public func createBan(
        identity: String?,
        ipCIDR: String?,
        reason: String,
        expiresAt: String?,
        disconnectActive: Bool = true
    ) async -> Result<AdminBan, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        let trimmedIdentity = identity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedIP = ipCIDR?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedIdentity.isEmpty || !trimmedIP.isEmpty else {
            return .failure(.invalidInput("Provide an identity, an IPv4/IPv6 CIDR, or both."))
        }
        var normalizedCIDR: String?
        if !trimmedIP.isEmpty {
            switch MumboCIDRValidator.validate(trimmedIP) {
            case let .success(validated):
                normalizedCIDR = validated.canonicalCIDR
            case let .failure(err):
                return .failure(.invalidInput(err.localizedDescription))
            }
        }
        do {
            let created = try await apiClient.adminCreateBan(
                AdminCreateBanRequest(
                    identity: trimmedIdentity.isEmpty ? nil : trimmedIdentity,
                    ipCIDR: normalizedCIDR,
                    reason: reason,
                    expiresAt: expiresAt,
                    disconnectActive: disconnectActive
                ),
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            adminBans.append(created)
            return .success(created)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    public func updateBan(
        id: String,
        identity: String?,
        ipCIDR: String?,
        reason: String?,
        expiry: AdminUpdateBanRequest.ExpiryPatch,
        expectedVersion: Int64
    ) async -> Result<AdminBan, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        var normalizedCIDR: String?
        if let ipCIDR {
            let trimmedIP = ipCIDR.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedIP.isEmpty {
                switch MumboCIDRValidator.validate(trimmedIP) {
                case let .success(validated):
                    normalizedCIDR = validated.canonicalCIDR
                case let .failure(err):
                    return .failure(.invalidInput(err.localizedDescription))
                }
            } else {
                normalizedCIDR = ""
            }
        }
        do {
            let updated = try await apiClient.adminUpdateBan(
                id: id,
                request: AdminUpdateBanRequest(
                    identity: identity,
                    ipCIDR: normalizedCIDR,
                    reason: reason,
                    expiry: expiry,
                    version: expectedVersion
                ),
                ifMatchVersion: expectedVersion,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            if let idx = adminBans.firstIndex(where: { $0.id == updated.id }) {
                adminBans[idx] = updated
            } else {
                adminBans.append(updated)
            }
            return .success(updated)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    public func deleteBan(
        id: String,
        expectedVersion: Int64
    ) async -> Result<Void, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        do {
            try await apiClient.adminDeleteBan(
                id: id,
                ifMatchVersion: expectedVersion,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            adminBans.removeAll { $0.id == id }
            return .success(())
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    // MARK: - RBAC Roles & Registered Users

    public func refreshRoles() async {
        guard let apiClient else { return }
        isLoadingRoles = true
        defer { isLoadingRoles = false }
        do {
            rbacRoles = try await apiClient.adminListRoles(bearerToken: adminBearerToken)
        } catch {
            moderationError = "Failed to load RBAC roles: \(error.localizedDescription)"
        }
    }

    public func refreshMediaNodes() async {
        guard let apiClient, isAdminAuthenticated else { return }
        isLoadingMediaNodes = true
        defer { isLoadingMediaNodes = false }
        do {
            adminMediaNodes = try await apiClient.adminListMediaNodes(bearerToken: adminBearerToken)
        } catch {
            moderationError = "Failed to load media nodes: \(Self.redactErrorMessage(error.localizedDescription))"
        }
    }

    public func refreshRegisteredUsers(
        query: String? = nil,
        role: String? = nil,
        status: RegisteredUserStatus? = nil
    ) async {
        guard let apiClient else { return }
        isLoadingRegisteredUsers = true
        defer { isLoadingRegisteredUsers = false }
        do {
            let response = try await apiClient.adminListUsers(
                query: query,
                role: role,
                status: status,
                bearerToken: adminBearerToken
            )
            registeredUsers = response.users
            registeredUsersTotal = response.total
        } catch {
            moderationError = "Failed to load registered users: \(error.localizedDescription)"
        }
    }

    public func createRegisteredUser(
        identity: String,
        displayName: String?,
        roles: [String]
    ) async -> Result<RegisteredUser, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIdentity.isEmpty else {
            return .failure(.invalidInput("Identity cannot be empty."))
        }
        do {
            let created = try await apiClient.adminCreateUser(
                CreateRegisteredUserRequest(
                    identity: trimmedIdentity,
                    displayName: displayName,
                    roles: roles.isEmpty ? nil : roles
                ),
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            registeredUsers.append(created)
            registeredUsersTotal = max(registeredUsersTotal + 1, registeredUsers.count)
            return .success(created)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    public func updateRegisteredUser(
        userID: String,
        displayName: String?,
        roles: [String]?,
        status: RegisteredUserStatus?,
        reason: String? = nil,
        expectedVersion: Int64
    ) async -> Result<RegisteredUserMutationResponse, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        do {
            let updated = try await apiClient.adminUpdateUser(
                userID: userID,
                request: UpdateRegisteredUserRequest(
                    displayName: displayName,
                    roles: roles,
                    status: status,
                    reason: reason,
                    version: expectedVersion
                ),
                ifMatchVersion: expectedVersion,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            let user = updated.asRegisteredUser
            if let idx = registeredUsers.firstIndex(where: { $0.id == user.id }) {
                registeredUsers[idx] = user
            }
            return .success(updated)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    /// Calls `DELETE /api/v1/admin/users/{userId}` and removes the user from `registeredUsers`
    /// ONLY after the server confirms deletion.
    public func deleteRegisteredUser(
        userID: String,
        expectedVersion: Int64
    ) async -> Result<DeleteRegisteredUserResponse, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        do {
            let response = try await apiClient.adminDeleteUser(
                userID: userID,
                ifMatchVersion: expectedVersion,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            if response.deleted {
                registeredUsers.removeAll { $0.id == userID }
                registeredUsersTotal = max(0, registeredUsersTotal - 1)
            }
            return .success(response)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    // MARK: - Channel Role/ACL Overrides

    public func fetchChannelRoleOverrides(
        channelID: String
    ) async -> Result<ChannelRoleOverridesResponse, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        do {
            let response = try await apiClient.adminGetChannelRoleOverrides(
                channelID: channelID,
                bearerToken: adminBearerToken
            )
            return .success(response)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    public func saveChannelRoleOverrides(
        channelID: String,
        draft: ChannelRoleOverrideDraft
    ) async -> Result<PutChannelRoleOverridesResponse, MumboModerationActionError> {
        guard let apiClient else {
            return .failure(.notConnected)
        }
        do {
            let response = try await apiClient.adminPutChannelRoleOverrides(
                channelID: channelID,
                request: draft.toPutRequest(),
                ifMatchVersion: draft.baseVersion > 0 ? draft.baseVersion : nil,
                bearerToken: adminBearerToken,
                csrfToken: adminSession?.csrfToken
            )
            return .success(response)
        } catch {
            return .failure(Self.mapModerationError(error))
        }
    }

    private static func mapModerationError(_ error: Error) -> MumboModerationActionError {
        if let apiError = error as? MumboAPIError {
            if apiError.isVersionConflict {
                return .versionConflict(
                    "This record was modified by another operator (409 version_conflict). Reload the latest version and try again."
                )
            }
            return .serverError(apiError.localizedDescription)
        }
        return .serverError(error.localizedDescription)
    }
}

@MainActor
private final class VoiceTransportAudioMixDriver: MumboAudioMixTransportDriver {
    private weak var transport: (any VoiceTransport)?

    init(transport: any VoiceTransport) {
        self.transport = transport
    }

    func applyDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting) {
        transport?.setDownlinkAudioRouting(routing)
    }

    func prepareLocalFoldUnsubscribe(identity: String, completion: @escaping @MainActor () -> Void) {
        guard let transport else {
            completion()
            return
        }
        transport.muteAndUnsubscribeRawAudioTrack(for: identity, completion: completion)
    }
}
