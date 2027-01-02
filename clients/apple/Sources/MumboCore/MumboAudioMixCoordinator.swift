import Foundation

// MARK: - Pure Core Audio-Mix Coordinator Types (Zero LiveKit / UI Imports)

/// Routing destination for an individual remote speaker's volume/mute controls.
public enum MumboAudioMixParticipantRoute: String, Equatable, Hashable, Sendable {
    /// Volume and mute are applied inside the server-side mix (`mumbo-mix:<self>`).
    /// Transport MUST NOT touch `RemoteAudioTrack.volume`.
    case server
    /// Speaker is received on a raw SFU track (either Direct mode or split out from Mixed mode).
    /// Local volume, mute, ducking, and per-user AU FX apply locally.
    case localTrack
}

/// Per-speaker anti-double-audio split/re-fold state machine phase (ADR-0009 §5).
public enum MumboAudioMixSpeakerPhase: String, Equatable, Hashable, Sendable {
    /// Speaker is inside `mumbo-mix:<self>`; raw SFU track is unsubscribed.
    case mixed
    /// `PUT { split: true }` is in flight or awaiting `applied_revision >= targetRevision`.
    /// Raw SFU track MUST remain unsubscribed while in this phase.
    case splitRequested
    /// Server acknowledged exclusion from the server mix; raw SFU track subscription is active/in progress.
    case rawSubscribing
    /// Speaker is split out onto its raw SFU track; excluded from server mix.
    case split
    /// Client is muting local playout and unsubscribing the raw SFU track BEFORE sending `PUT { split: false }`.
    case foldRequested
    /// Raw SFU track is unsubscribed; `PUT { split: false }` has been sent and is syncing back into the mix.
    case foldSyncing
}

/// Live in-room mode transition state (`mixed <-> direct`, zero reconnect).
public enum MumboAudioMixRoomTransition: String, Equatable, Hashable, Sendable {
    case idle
    case switchingToMixed
    case switchingToDirect
}

/// Published snapshot of downlink audio-mix status for Preferences, Popover, Audio Plugin Mixer, and Stats.
public struct MumboAudioMixStatus: Equatable, Hashable, Sendable {
    public let mode: MumboDownlinkAudioMode
    public let reason: MumboAudioMixReason
    public let mixerIdentity: String
    public let mixTrackName: String
    public let sampleRateHz: Int
    public let channels: Int
    /// `1` when effective mode is `.mixed`, otherwise `0`.
    public let mixedTrackCount: Int
    /// Number of remote speakers currently split out onto raw tracks while in `.mixed` mode.
    public let splitCount: Int
    /// Number of direct remote speaker tracks while in `.direct` mode.
    public let directTrackCount: Int
    /// Remote speaker identities currently split out onto local tracks (or subscribing after ack).
    public let splitIdentities: Set<String>
    /// Remote speaker identities with an in-flight split or fold handshake.
    public let pendingSplitIdentities: Set<String>
    /// Scoped per-speaker failure messages (e.g., single-speaker ACK timeout). Never drags the whole room to `.direct`.
    public let failedSplitIdentities: [String: String]
    /// `true` while a live in-room `mixed <-> direct` switch is in progress.
    public let isModeSwitchInFlight: Bool
    public let syncState: MumboAudioMixSyncState
    public let revision: Int64
    public let appliedRevision: Int64
    public let isMixerHealthy: Bool
    public let serverSupportsAudioMix: Bool
    public let isE2EEChannel: Bool

    public static let defaultDirect = MumboAudioMixStatus(
        mode: .direct,
        reason: .mixerUnavailable,
        mixerIdentity: MumboAudioMixInfo.defaultMixerIdentity,
        mixTrackName: "",
        sampleRateHz: MumboAudioMixInfo.defaultSampleRateHz,
        channels: MumboAudioMixInfo.defaultChannels,
        mixedTrackCount: 0,
        splitCount: 0,
        directTrackCount: 0,
        splitIdentities: [],
        pendingSplitIdentities: [],
        failedSplitIdentities: [:],
        isModeSwitchInFlight: false,
        syncState: .unavailable,
        revision: 0,
        appliedRevision: 0,
        isMixerHealthy: false,
        serverSupportsAudioMix: false,
        isE2EEChannel: false
    )

    public init(
        mode: MumboDownlinkAudioMode,
        reason: MumboAudioMixReason,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity,
        mixTrackName: String = "",
        sampleRateHz: Int = MumboAudioMixInfo.defaultSampleRateHz,
        channels: Int = MumboAudioMixInfo.defaultChannels,
        mixedTrackCount: Int,
        splitCount: Int,
        directTrackCount: Int,
        splitIdentities: Set<String> = [],
        pendingSplitIdentities: Set<String> = [],
        failedSplitIdentities: [String: String] = [:],
        isModeSwitchInFlight: Bool = false,
        syncState: MumboAudioMixSyncState = .applied,
        revision: Int64 = 0,
        appliedRevision: Int64 = 0,
        isMixerHealthy: Bool = true,
        serverSupportsAudioMix: Bool = false,
        isE2EEChannel: Bool = false
    ) {
        self.mode = mode
        self.reason = reason
        self.mixerIdentity = mixerIdentity
        self.mixTrackName = mixTrackName
        self.sampleRateHz = sampleRateHz
        self.channels = channels
        self.mixedTrackCount = mixedTrackCount
        self.splitCount = splitCount
        self.directTrackCount = directTrackCount
        self.splitIdentities = splitIdentities
        self.pendingSplitIdentities = pendingSplitIdentities
        self.failedSplitIdentities = failedSplitIdentities
        self.isModeSwitchInFlight = isModeSwitchInFlight
        self.syncState = syncState
        self.revision = revision
        self.appliedRevision = appliedRevision
        self.isMixerHealthy = isMixerHealthy
        self.serverSupportsAudioMix = serverSupportsAudioMix
        self.isE2EEChannel = isE2EEChannel
    }
}

/// Declarative downlink audio routing directive delivered to `VoiceTransport`.
public struct MumboDownlinkAudioRouting: Equatable, Hashable, Sendable {
    public let mode: MumboDownlinkAudioMode
    public let reason: MumboAudioMixReason
    public let mixerIdentity: String
    public let mixTrackName: String
    /// Raw remote microphone identities that must be subscribed when `mode == .mixed`.
    public let subscribedRawIdentities: Set<String>
    /// Remote speaker identities routed through local `RemoteAudioTrack.volume` / local ducking.
    public let locallyRoutedIdentities: Set<String>
    /// Remote speaker identities whose local raw playout must be muted immediately prior to unsubscribe (fold step 1).
    public let locallyMutedForFoldIdentities: Set<String>
    /// Whether `mumbo-mix:<self>` should be subscribed right now.
    public let subscribeMixTrack: Bool
    /// Whether `mumbo-mix:<self>` playout must stay muted while `direct -> mixed` waits for switch-over.
    public let muteMixTrackPlayout: Bool
    /// Public status snapshot mirrored onto `VoiceTransport.downlinkAudioStatus`.
    public let status: MumboAudioMixStatus

    public static let defaultDirect = MumboDownlinkAudioRouting(
        mode: .direct,
        reason: .mixerUnavailable,
        mixerIdentity: MumboAudioMixInfo.defaultMixerIdentity,
        mixTrackName: "",
        subscribedRawIdentities: [],
        locallyRoutedIdentities: [],
        locallyMutedForFoldIdentities: [],
        subscribeMixTrack: false,
        muteMixTrackPlayout: false,
        status: .defaultDirect
    )

    public init(
        mode: MumboDownlinkAudioMode,
        reason: MumboAudioMixReason,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity,
        mixTrackName: String = "",
        subscribedRawIdentities: Set<String> = [],
        locallyRoutedIdentities: Set<String> = [],
        locallyMutedForFoldIdentities: Set<String> = [],
        subscribeMixTrack: Bool = false,
        muteMixTrackPlayout: Bool = false,
        status: MumboAudioMixStatus
    ) {
        self.mode = mode
        self.reason = reason
        self.mixerIdentity = mixerIdentity
        self.mixTrackName = mixTrackName
        self.subscribedRawIdentities = subscribedRawIdentities
        self.locallyRoutedIdentities = locallyRoutedIdentities
        self.locallyMutedForFoldIdentities = locallyMutedForFoldIdentities
        self.subscribeMixTrack = subscribeMixTrack
        self.muteMixTrackPlayout = muteMixTrackPlayout
        self.status = status
    }
}

/// Transport-originated downlink audio-mix lifecycle events forwarded back to the coordinator.
public enum MumboDownlinkAudioTransportEvent: Equatable, Sendable {
    case mixTrackSubscribed(trackName: String)
    case mixTrackUnsubscribed(trackName: String)
    case mixerParticipantLeft(identity: String)
    case remoteParticipantJoined(identity: String)
    case remoteParticipantLeft(identity: String)
    case rawTrackSubscribed(identity: String)
    case rawTrackUnsubscribed(identity: String)
    case roomDisconnected
}

// MARK: - Injectable Clock, Scheduler, Server Sync, Transport Driver, and Plugin Observer

public protocol MumboAudioMixClock: Sendable {
    var now: TimeInterval { get }
}

public struct MumboSystemAudioMixClock: MumboAudioMixClock {
    public init() {}
    public var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

@MainActor
public protocol MumboAudioMixTimerToken: AnyObject {
    func cancel()
}

@MainActor
public protocol MumboAudioMixScheduler: AnyObject {
    @discardableResult
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> any MumboAudioMixTimerToken
}

private final class MumboTaskTimerToken: MumboAudioMixTimerToken {
    private var task: Task<Void, Never>?

    init(task: Task<Void, Never>) {
        self.task = task
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

@MainActor
public final class MumboTaskAudioMixScheduler: MumboAudioMixScheduler {
    public init() {}

    @discardableResult
    public func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> any MumboAudioMixTimerToken {
        let clampedMs = max(0, Int((delay * 1_000.0).rounded()))
        let task = Task { @MainActor in
            if clampedMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(clampedMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            action()
        }
        return MumboTaskTimerToken(task: task)
    }
}

/// Abstract server preference sync transport used by `MumboAudioMixCoordinator`.
/// Returning `nil` from any method signals endpoint missing (`404`/`501`) or feature disabled (silent direct fallback).
public protocol MumboAudioMixServerSync: Sendable {
    func fetchPreferences(channelID: String) async throws -> MumboAudioMixPreferences?
    func putPreferences(channelID: String, update: MumboAudioMixPreferencesUpdate) async throws -> MumboAudioMixPreferences?
    func deletePreferences(channelID: String) async throws -> MumboAudioMixPreferences?
}

/// Narrow Core-side protocol so `MumboCore` observes per-user remote plugin changes without importing `MumboUI`.
@MainActor
public protocol MumboRemotePluginObserver: AnyObject {
    var enabledRemotePluginIdentities: Set<String> { get }
    var onEnabledRemotePluginIdentitiesChange: ((Set<String>) -> Void)? { get set }
}

/// Transport hook driven by `MumboAudioMixCoordinator` for declarative routing and fold-before-PUT unsubscribes.
@MainActor
public protocol MumboAudioMixTransportDriver: AnyObject {
    func applyDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting)
    func prepareLocalFoldUnsubscribe(identity: String, completion: @escaping @MainActor () -> Void)
}

/// Default `MumboAPIClient`-backed implementation of `MumboAudioMixServerSync`.
public struct MumboAPIAudioMixServerSync: MumboAudioMixServerSync {
    private let apiClient: MumboAPIClient
    private let bearerTokenProvider: @Sendable () -> String?
    private let identityProvider: @Sendable () -> String?

    public init(
        apiClient: MumboAPIClient,
        bearerTokenProvider: @escaping @Sendable () -> String?,
        identityProvider: @escaping @Sendable () -> String? = { nil }
    ) {
        self.apiClient = apiClient
        self.bearerTokenProvider = bearerTokenProvider
        self.identityProvider = identityProvider
    }

    public func fetchPreferences(channelID: String) async throws -> MumboAudioMixPreferences? {
        guard let token = bearerTokenProvider(), !token.isEmpty else {
            throw MumboAPIError.httpError(statusCode: 401, code: "unauthorized", message: "missing join token")
        }
        return try await apiClient.fetchAudioMixPreferences(
            channelID: channelID,
            bearerToken: token,
            identity: identityProvider()
        )
    }

    public func putPreferences(channelID: String, update: MumboAudioMixPreferencesUpdate) async throws -> MumboAudioMixPreferences? {
        guard let token = bearerTokenProvider(), !token.isEmpty else {
            throw MumboAPIError.httpError(statusCode: 401, code: "unauthorized", message: "missing join token")
        }
        return try await apiClient.putAudioMixPreferences(
            channelID: channelID,
            request: update,
            bearerToken: token,
            identity: identityProvider()
        )
    }

    public func deletePreferences(channelID: String) async throws -> MumboAudioMixPreferences? {
        guard let token = bearerTokenProvider(), !token.isEmpty else {
            throw MumboAPIError.httpError(statusCode: 401, code: "unauthorized", message: "missing join token")
        }
        return try await apiClient.deleteAudioMixPreferences(
            channelID: channelID,
            bearerToken: token,
            identity: identityProvider()
        )
    }
}

// MARK: - MumboAudioMixCoordinator

/// Pure `MumboCore` coordinator implementing ADR-0009 server-mixed downlink audio,
/// ~50 ms debounced per-speaker volume/mute sync, auto-split/re-fold on enabled remote plugins
/// and persisted per-`(serverKey, remoteUserIdentity)` manual splits, anti-double-audio handshake,
/// live in-room `mixed <-> direct` hot-switching, and scoped single-speaker failure isolation.
@MainActor
public final class MumboAudioMixCoordinator {
    nonisolated public static let defaultVolumeDebounceSeconds: TimeInterval = 0.050
    nonisolated public static let defaultSpeakerAckTimeoutSeconds: TimeInterval = 3.0
    nonisolated public static let defaultModeSwitchTimeoutSeconds: TimeInterval = 3.0
    nonisolated public static let defaultMixTrackMissingGraceSeconds: TimeInterval = 3.0
    nonisolated public static let defaultAckPollIntervalSeconds: TimeInterval = 0.050

    private struct SpeakerState {
        var phase: MumboAudioMixSpeakerPhase = .mixed
        var pendingSplitTargetRevision: Int64?
        var pendingFoldTargetRevision: Int64?
        var ackTimeoutToken: (any MumboAudioMixTimerToken)?
        var scopedError: String?
    }

    private let clock: any MumboAudioMixClock
    private let scheduler: any MumboAudioMixScheduler
    private var serverSync: (any MumboAudioMixServerSync)?
    private weak var transportDriver: (any MumboAudioMixTransportDriver)?

    public let volumeDebounceSeconds: TimeInterval
    public let speakerAckTimeoutSeconds: TimeInterval
    public let modeSwitchTimeoutSeconds: TimeInterval
    public let mixTrackMissingGraceSeconds: TimeInterval
    public let ackPollIntervalSeconds: TimeInterval

    // Session & capability state
    private var sessionGeneration: UInt64 = 0
    private var activeChannelID: String?
    private var serverSupportsAudioMix: Bool = false
    private var isE2EEChannel: Bool = false
    private var isMixerHealthy: Bool = false
    private var userPreferredMode: MumboDownlinkAudioMode = .mixed
    private var effectiveMode: MumboDownlinkAudioMode = .direct
    private var effectiveReason: MumboAudioMixReason = .mixerUnavailable
    private var mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    private var mixTrackName: String = ""
    private var sampleRateHz: Int = MumboAudioMixInfo.defaultSampleRateHz
    private var channels: Int = MumboAudioMixInfo.defaultChannels

    // Speaker & preference inputs
    private var knownRemoteIdentities: Set<String> = []
    private var manualSplitIdentities: Set<String> = []
    private var enabledPluginIdentities: Set<String> = []
    private var speakerPreferences: [String: ParticipantAudioPreference] = [:]
    private var speakerStates: [String: SpeakerState] = [:]
    private var syncedServerSpeakerKeys: Set<String> = []

    // Revision & sync tracking (ADR-0009 §5 monotonic non-contiguous revisions)
    private var latestKnownRevision: Int64 = 0
    private var latestAppliedRevision: Int64 = 0
    private var latestSyncState: MumboAudioMixSyncState = .unavailable
    private var pendingSyncRevisionValue: Int64?

    // Live in-room mode switching & timers
    private var roomTransition: MumboAudioMixRoomTransition = .idle
    private var pendingModeSwitchTargetRevision: Int64?
    private var isMixTrackSubscribed: Bool = false
    private var volumeDebounceToken: (any MumboAudioMixTimerToken)?
    private var ackPollToken: (any MumboAudioMixTimerToken)?
    private var modeSwitchTimeoutToken: (any MumboAudioMixTimerToken)?
    private var mixTrackMissingGraceToken: (any MumboAudioMixTimerToken)?
    private var isAckPollInFlight: Bool = false

    // Callbacks
    public var onStatusChange: ((MumboAudioMixStatus) -> Void)?
    public var onRoutingChange: ((MumboDownlinkAudioRouting) -> Void)?
    public var onAutoSplitForPlugins: ((String) -> Void)?
    public var onScopedSpeakerFailure: ((String, String) -> Void)?

    public private(set) var currentStatus: MumboAudioMixStatus = .defaultDirect
    public private(set) var currentRouting: MumboDownlinkAudioRouting = .defaultDirect

    public init(
        clock: any MumboAudioMixClock = MumboSystemAudioMixClock(),
        scheduler: (any MumboAudioMixScheduler)? = nil,
        serverSync: (any MumboAudioMixServerSync)? = nil,
        transportDriver: (any MumboAudioMixTransportDriver)? = nil,
        volumeDebounceSeconds: TimeInterval = defaultVolumeDebounceSeconds,
        speakerAckTimeoutSeconds: TimeInterval = defaultSpeakerAckTimeoutSeconds,
        modeSwitchTimeoutSeconds: TimeInterval = defaultModeSwitchTimeoutSeconds,
        mixTrackMissingGraceSeconds: TimeInterval = defaultMixTrackMissingGraceSeconds,
        ackPollIntervalSeconds: TimeInterval = defaultAckPollIntervalSeconds
    ) {
        self.clock = clock
        self.scheduler = scheduler ?? MumboTaskAudioMixScheduler()
        self.serverSync = serverSync
        self.transportDriver = transportDriver
        self.volumeDebounceSeconds = max(0.0, volumeDebounceSeconds)
        self.speakerAckTimeoutSeconds = max(0.05, speakerAckTimeoutSeconds)
        self.modeSwitchTimeoutSeconds = max(0.05, modeSwitchTimeoutSeconds)
        self.mixTrackMissingGraceSeconds = max(0.05, mixTrackMissingGraceSeconds)
        self.ackPollIntervalSeconds = max(0.005, ackPollIntervalSeconds)
        recomputeAndEmit()
    }

    public func setServerSync(_ serverSync: (any MumboAudioMixServerSync)?) {
        self.serverSync = serverSync
    }

    public func setTransportDriver(_ driver: (any MumboAudioMixTransportDriver)?) {
        self.transportDriver = driver
    }

    // MARK: - Queries

    public var pendingSyncRevision: Int64? {
        pendingSyncRevisionValue
    }

    /// Identities currently routed locally because they are split out of the server mix.
    public var splitIdentities: Set<String> {
        currentStatus.splitIdentities
    }

    public var currentRoomTransition: MumboAudioMixRoomTransition {
        roomTransition
    }

    public func speakerPhase(for identity: String) -> MumboAudioMixSpeakerPhase {
        speakerStates[identity]?.phase ?? .mixed
    }

    public func isManuallySplit(_ identity: String) -> Bool {
        manualSplitIdentities.contains(identity)
    }

    public func hasEnabledPlugins(_ identity: String) -> Bool {
        enabledPluginIdentities.contains(identity)
    }

    public func desiredSplit(for identity: String) -> Bool {
        guard isValidHumanSpeaker(identity) else { return false }
        return manualSplitIdentities.contains(identity) || enabledPluginIdentities.contains(identity)
    }

    public func routing(for identity: String) -> MumboAudioMixParticipantRoute {
        if effectiveMode == .direct {
            return .localTrack
        }
        guard let state = speakerStates[identity] else {
            return .server
        }
        switch state.phase {
        case .rawSubscribing, .split, .foldRequested:
            return .localTrack
        case .mixed, .splitRequested, .foldSyncing:
            return .server
        }
    }

    /// Returns whether `identity` currently has an active audio-mix preference that can switch live to mixed mode.
    public var canHotSwitchToMixed: Bool {
        activeChannelID != nil && !isE2EEChannel && serverSupportsAudioMix && isMixerHealthy
    }

    // MARK: - Server Info & Session Lifecycle

    public func updateServerCapabilities(supportsServerAudioMix: Bool) {
        serverSupportsAudioMix = supportsServerAudioMix
        if !supportsServerAudioMix && activeChannelID == nil {
            isMixerHealthy = false
            effectiveMode = .direct
            effectiveReason = .mixerUnavailable
        }
        recomputeAndEmit()
    }

    public func setDisconnectedPreferenceState(
        userPreferredMode: MumboDownlinkAudioMode,
        manualSplitIdentities: Set<String>,
        enabledPluginIdentities: Set<String>
    ) {
        self.userPreferredMode = userPreferredMode
        self.manualSplitIdentities = sanitizeIdentities(manualSplitIdentities)
        self.enabledPluginIdentities = sanitizeIdentities(enabledPluginIdentities)
        if activeChannelID == nil {
            recomputeAndEmit()
        }
    }

    /// Configures the coordinator for a channel join using the newly minted `JoinTokenResponse`
    /// and returns the initial declarative routing directive to hand to `VoiceTransport` BEFORE room connect.
    @discardableResult
    public func configureForChannelJoin(
        channelID: String,
        listenerIdentity: String,
        audioMix: MumboAudioMixInfo?,
        isE2EE: Bool,
        serverSupportsAudioMix: Bool,
        userPreferredMode: MumboDownlinkAudioMode,
        persistedManualSplits: Set<String>,
        persistedAudioPreferences: [String: ParticipantAudioPreference],
        enabledPluginIdentities: Set<String>,
        initialRemoteIdentities: Set<String> = []
    ) -> MumboDownlinkAudioRouting {
        cancelAllTimers()
        sessionGeneration &+= 1
        activeChannelID = channelID
        self.serverSupportsAudioMix = serverSupportsAudioMix
        self.isE2EEChannel = isE2EE || (audioMix?.reason == .e2ee)
        self.userPreferredMode = userPreferredMode
        self.mixerIdentity = audioMix?.mixerIdentity ?? MumboAudioMixInfo.defaultMixerIdentity
        let resolvedTrackName: String = {
            if let name = audioMix?.mixTrackName, !name.isEmpty {
                return name
            }
            return listenerIdentity.isEmpty ? "" : MumboAudioMixInfo.defaultMixTrackName(for: listenerIdentity)
        }()
        self.mixTrackName = resolvedTrackName
        self.sampleRateHz = audioMix?.sampleRateHz ?? MumboAudioMixInfo.defaultSampleRateHz
        self.channels = audioMix?.channels ?? MumboAudioMixInfo.defaultChannels

        self.manualSplitIdentities = sanitizeIdentities(persistedManualSplits)
        self.enabledPluginIdentities = sanitizeIdentities(enabledPluginIdentities)
        self.speakerPreferences = sanitizeAudioPreferences(persistedAudioPreferences)
        self.knownRemoteIdentities = sanitizeIdentities(initialRemoteIdentities)
        self.speakerStates = [:]
        self.syncedServerSpeakerKeys = []
        self.latestKnownRevision = 0
        self.latestAppliedRevision = 0
        self.pendingSyncRevisionValue = nil
        self.roomTransition = .idle
        self.pendingModeSwitchTargetRevision = nil
        self.isMixTrackSubscribed = false
        self.isAckPollInFlight = false

        // Resolve initial effective mode strictly in ADR-0009 §3 precedence order.
        if self.isE2EEChannel {
            self.isMixerHealthy = false
            self.effectiveMode = .direct
            self.effectiveReason = .e2ee
            self.latestSyncState = .unavailable
        } else if let audioMix {
            if audioMix.reason == .mixerUnavailable || audioMix.reason.isUnknown {
                self.isMixerHealthy = false
                self.effectiveMode = .direct
                self.effectiveReason = audioMix.reason
                self.latestSyncState = .unavailable
            } else if audioMix.reason == .clientOverride || audioMix.effectiveMode == .direct {
                // Mixer is healthy when the server reports server_audio_mix and direct was chosen only by client_override.
                self.isMixerHealthy = serverSupportsAudioMix
                self.effectiveMode = .direct
                self.effectiveReason = .clientOverride
                self.latestSyncState = .applied
            } else {
                // Mixed mode active (default).
                self.isMixerHealthy = true
                self.serverSupportsAudioMix = true
                self.effectiveMode = .mixed
                self.effectiveReason = .default
                self.latestSyncState = .applied
            }
        } else {
            // Older server or token without `audio_mix` ⇒ direct fallback.
            self.isMixerHealthy = false
            self.effectiveMode = .direct
            self.effectiveReason = .mixerUnavailable
            self.latestSyncState = .unavailable
        }

        // Anti-double-audio on join: speakers that need split stay unsubscribed (in `.splitRequested`)
        // until the post-join hydration PUT receives server ACK (`applied_revision >= revision`).
        if effectiveMode == .mixed {
            let candidates = hydrationSplitCandidates()
            for id in candidates {
                speakerStates[id] = SpeakerState(phase: .splitRequested)
            }
        }

        recomputeAndEmit()
        return currentRouting
    }

    /// Hydrates persisted per-`(serverKey, remoteUserIdentity)` volumes, mutes, manual splits,
    /// and enabled remote plugins to the server right after channel join (Amendment #3).
    public func hydrateAfterChannelJoin(remoteIdentities: Set<String> = []) {
        let sanitized = sanitizeIdentities(remoteIdentities)
        knownRemoteIdentities.formUnion(sanitized)

        guard activeChannelID != nil else {
            recomputeAndEmit()
            return
        }
        guard effectiveMode == .mixed else {
            recomputeAndEmit()
            return
        }

        let desiredSplits = hydrationSplitCandidates()
        var newlyRequestedSplits: Set<String> = []
        for id in desiredSplits {
            var state = speakerStates[id] ?? SpeakerState()
            if state.phase == .mixed || state.phase == .splitRequested {
                state.phase = .splitRequested
                state.scopedError = nil
                speakerStates[id] = state
                newlyRequestedSplits.insert(id)
            }
        }

        let map = buildSpeakerPayloadMap(desiredSplitIdentities: desiredSplits)
        recomputeAndEmit()

        guard !map.isEmpty else {
            return
        }
        for id in newlyRequestedSplits {
            armSpeakerAckTimeout(for: id)
        }
        sendPreferencesPut(
            mode: nil,
            speakers: map,
            scopedSplitIdentities: newlyRequestedSplits,
            scopedFoldIdentities: [],
            isModeSwitch: nil
        )
    }

    /// Called when a remote participant joins the active channel later (Amendment #3).
    /// Automatically initiates the anti-double-audio split handshake if this identity has a persisted
    /// manual split or enabled remote plugin, and hydrates saved volume/mute if non-default.
    public func handleRemoteParticipantJoined(_ identity: String) {
        guard isValidHumanSpeaker(identity) else { return }
        let inserted = knownRemoteIdentities.insert(identity).inserted

        guard activeChannelID != nil else {
            recomputeAndEmit()
            return
        }

        if effectiveMode == .mixed {
            if desiredSplit(for: identity) {
                let phase = speakerPhase(for: identity)
                if phase == .mixed || phase == .foldSyncing {
                    requestSplitHandshake(for: identity)
                    return
                }
            } else if let pref = speakerPreferences[identity], !pref.isDefault, !syncedServerSpeakerKeys.contains(identity) {
                scheduleVolumeSyncDebounce()
            }
        }

        if inserted {
            recomputeAndEmit()
        }
    }

    public func handleRemoteParticipantLeft(_ identity: String) {
        guard isValidHumanSpeaker(identity) else { return }
        knownRemoteIdentities.remove(identity)
        if var state = speakerStates[identity] {
            state.ackTimeoutToken?.cancel()
            state.ackTimeoutToken = nil
            speakerStates.removeValue(forKey: identity)
        }
        recomputeAndEmit()
    }

    public func handleRoomDisconnected() {
        cancelAllTimers()
        sessionGeneration &+= 1
        activeChannelID = nil
        roomTransition = .idle
        pendingModeSwitchTargetRevision = nil
        isMixTrackSubscribed = false
        isAckPollInFlight = false
        knownRemoteIdentities = []
        speakerStates = [:]
        syncedServerSpeakerKeys = []
        latestKnownRevision = 0
        latestAppliedRevision = 0
        pendingSyncRevisionValue = nil
        if !serverSupportsAudioMix {
            effectiveMode = .direct
            effectiveReason = .mixerUnavailable
            isMixerHealthy = false
            latestSyncState = .unavailable
        } else {
            effectiveMode = userPreferredMode
            effectiveReason = userPreferredMode == .mixed ? .default : .clientOverride
            latestSyncState = .applied
        }
        recomputeAndEmit()
    }

    // MARK: - Live In-Room Mode Switching (Amendment #2, Zero Reconnect)

    public func requestModeSwitch(to targetMode: MumboDownlinkAudioMode) {
        userPreferredMode = targetMode

        guard activeChannelID != nil else {
            if serverSupportsAudioMix {
                effectiveMode = targetMode
                effectiveReason = targetMode == .mixed ? .default : .clientOverride
            }
            recomputeAndEmit()
            return
        }

        // Cannot enter mixed mode on E2EE, legacy server, or unhealthy mixer.
        if targetMode == .mixed {
            guard !isE2EEChannel, serverSupportsAudioMix, isMixerHealthy else {
                recomputeAndEmit()
                return
            }
            if effectiveMode == .mixed && roomTransition == .idle {
                recomputeAndEmit()
                return
            }
            if roomTransition == .switchingToMixed {
                return
            }
            beginLiveSwitchToMixed()
        } else {
            if effectiveMode == .direct && roomTransition == .idle {
                recomputeAndEmit()
                return
            }
            beginLiveSwitchToDirect()
        }
    }

    private func beginLiveSwitchToDirect() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()
        cancelAllSpeakerAckTimeouts()

        roomTransition = .switchingToDirect
        pendingModeSwitchTargetRevision = nil
        effectiveMode = .direct
        effectiveReason = isE2EEChannel ? .e2ee : (isMixerHealthy ? .clientOverride : .mixerUnavailable)
        isMixTrackSubscribed = false
        speakerStates = [:]

        // Step 1 & 2 (anti-double-audio): immediately unsubscribe `mumbo-mix:<self>`,
        // subscribe all remote raw tracks, and restore saved local volume/mute/FX.
        let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: allDesiredSplitIdentities())
        roomTransition = .idle
        recomputeAndEmit()

        // Step 3: push PUT { mode: "direct", speakers } preserving persisted/FX split speakers.
        sendPreferencesPut(
            mode: .direct,
            speakers: speakers,
            scopedSplitIdentities: [],
            scopedFoldIdentities: [],
            isModeSwitch: .direct
        )
    }

    private func beginLiveSwitchToMixed() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()

        roomTransition = .switchingToMixed
        pendingModeSwitchTargetRevision = nil

        // Keep effectiveMode == .direct while waiting so raw tracks remain subscribed with ZERO dropped audio,
        // while instructing transport to subscribe `mumbo-mix:<self>` with playout muted until switch-over.
        recomputeAndEmit()

        let expectedGen = sessionGeneration
        modeSwitchTimeoutToken = scheduler.schedule(after: modeSwitchTimeoutSeconds) { [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            self.handleModeSwitchToMixedTimeout()
        }

        let desiredSplits = allDesiredSplitIdentities()
        let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: desiredSplits)
        sendPreferencesPut(
            mode: .mixed,
            speakers: speakers,
            scopedSplitIdentities: [],
            scopedFoldIdentities: [],
            isModeSwitch: .mixed
        )
    }

    private func tryCompleteModeSwitchToMixed() {
        guard roomTransition == .switchingToMixed,
              let targetRev = pendingModeSwitchTargetRevision,
              latestAppliedRevision >= targetRev,
              isMixTrackSubscribed else {
            return
        }

        cancelModeSwitchTimeout()
        cancelAckPoll()
        roomTransition = .idle
        pendingModeSwitchTargetRevision = nil
        effectiveMode = .mixed
        effectiveReason = .default
        latestSyncState = .applied

        // All desired split speakers already have their raw tracks subscribed from direct mode
        // AND the server just acknowledged `split: true` at `applied_revision >= targetRev`.
        var nextStates: [String: SpeakerState] = [:]
        for id in activeDesiredSplitIdentities() {
            nextStates[id] = SpeakerState(phase: .split)
        }
        speakerStates = nextStates

        // Atomic switch-over: unmute `mumbo-mix:<self>` and unsubscribe all non-split raw tracks.
        recomputeAndEmit()
    }

    private func handleModeSwitchToMixedTimeout() {
        guard roomTransition == .switchingToMixed else { return }
        cancelModeSwitchTimeout()
        cancelAckPoll()
        roomTransition = .idle
        pendingModeSwitchTargetRevision = nil
        isMixTrackSubscribed = false
        effectiveMode = .direct
        effectiveReason = isE2EEChannel ? .e2ee : (isMixerHealthy ? .clientOverride : .mixerUnavailable)
        // Stay cleanly in direct mode with zero dropped audio (raw tracks were never unsubscribed).
        recomputeAndEmit()

        // Best-effort reconcile server back to direct so server and client stay aligned.
        if !isE2EEChannel && serverSupportsAudioMix && isMixerHealthy {
            let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: allDesiredSplitIdentities())
            sendPreferencesPut(
                mode: .direct,
                speakers: speakers,
                scopedSplitIdentities: [],
                scopedFoldIdentities: [],
                isModeSwitch: nil
            )
        }
    }

    // MARK: - Per-Speaker Volume, Mute, Manual Split, and Plugin Auto-Split

    /// Updates a speaker's volume (non-blocking). In Mixed mode for non-split speakers,
    /// coalesces updates with a `~50 ms` trailing debounce to the server API without touching local track volume.
    public func setSpeakerVolume(identity: String, volume: Double) {
        guard isValidHumanSpeaker(identity) else { return }
        let clamped = ParticipantAudioPreference.clampVolume(volume)
        var pref = speakerPreferences[identity] ?? .default
        pref.volume = clamped
        storeLocalSpeakerPreference(pref, for: identity)
        if activeChannelID != nil && (effectiveMode == .mixed || roomTransition == .switchingToMixed) {
            scheduleVolumeSyncDebounce()
        }
    }

    /// Updates a speaker's local mute (non-blocking).
    public func setSpeakerMuted(identity: String, muted: Bool) {
        guard isValidHumanSpeaker(identity) else { return }
        var pref = speakerPreferences[identity] ?? .default
        pref.isLocallyMuted = muted
        storeLocalSpeakerPreference(pref, for: identity)
        if activeChannelID != nil && (effectiveMode == .mixed || roomTransition == .switchingToMixed) {
            scheduleVolumeSyncDebounce()
        }
    }

    public func resetSpeakerAudio(identity: String) {
        guard isValidHumanSpeaker(identity) else { return }
        storeLocalSpeakerPreference(.default, for: identity)
        if activeChannelID != nil && (effectiveMode == .mixed || roomTransition == .switchingToMixed) {
            scheduleVolumeSyncDebounce()
        }
    }

    /// Sets or clears manual split for `identity` (persisted externally per `(serverKey, identity)`).
    public func setManualSplit(identity: String, split: Bool) {
        guard isValidHumanSpeaker(identity) else { return }
        if split {
            manualSplitIdentities.insert(identity)
        } else {
            manualSplitIdentities.remove(identity)
        }

        guard activeChannelID != nil else {
            recomputeAndEmit()
            return
        }

        if effectiveMode == .mixed {
            reconcileSpeakerSplit(identity: identity)
        } else if roomTransition == .switchingToMixed {
            // Re-sync speakers map during an in-flight switch to mixed.
            let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: allDesiredSplitIdentities())
            sendPreferencesPut(
                mode: .mixed,
                speakers: speakers,
                scopedSplitIdentities: [],
                scopedFoldIdentities: [],
                isModeSwitch: .mixed
            )
        } else {
            recomputeAndEmit()
        }
    }

    /// Updates the set of remote identities that have at least one enabled (non-bypassed) plugin
    /// on `MumboTrackKey.remoteUser(identity:)`.
    public func setEnabledPluginIdentities(_ nextRaw: Set<String>) {
        let next = sanitizeIdentities(nextRaw)
        guard next != enabledPluginIdentities else { return }
        let added = next.subtracting(enabledPluginIdentities)
        let removed = enabledPluginIdentities.subtracting(next)
        enabledPluginIdentities = next

        guard activeChannelID != nil else {
            recomputeAndEmit()
            return
        }

        if effectiveMode == .mixed {
            for id in added where !manualSplitIdentities.contains(id) {
                onAutoSplitForPlugins?(id)
            }
            let affected = added.union(removed)
            reconcileSpeakerSplits(identities: affected)
        } else if roomTransition == .switchingToMixed {
            let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: allDesiredSplitIdentities())
            sendPreferencesPut(
                mode: .mixed,
                speakers: speakers,
                scopedSplitIdentities: [],
                scopedFoldIdentities: [],
                isModeSwitch: .mixed
            )
        } else {
            recomputeAndEmit()
        }
    }

    // MARK: - Transport Events & Fallbacks

    public func handleTransportEvent(_ event: MumboDownlinkAudioTransportEvent) {
        switch event {
        case let .mixTrackSubscribed(trackName):
            guard !mixTrackName.isEmpty, trackName == mixTrackName else { return }
            isMixTrackSubscribed = true
            cancelMixTrackMissingGrace()
            if roomTransition == .switchingToMixed {
                tryCompleteModeSwitchToMixed()
            } else {
                recomputeAndEmit()
            }

        case let .mixTrackUnsubscribed(trackName):
            guard !mixTrackName.isEmpty, trackName == mixTrackName else { return }
            isMixTrackSubscribed = false
            if effectiveMode == .mixed && roomTransition == .idle {
                armMixTrackMissingGrace()
            }

        case let .mixerParticipantLeft(identity):
            guard identity == mixerIdentity else { return }
            isMixTrackSubscribed = false
            if effectiveMode == .mixed || roomTransition == .switchingToMixed {
                fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
            } else {
                isMixerHealthy = false
                if !isE2EEChannel {
                    effectiveReason = .mixerUnavailable
                    latestSyncState = .unavailable
                }
                recomputeAndEmit()
            }

        case let .remoteParticipantJoined(identity):
            handleRemoteParticipantJoined(identity)

        case let .remoteParticipantLeft(identity):
            handleRemoteParticipantLeft(identity)

        case let .rawTrackSubscribed(identity):
            guard isValidHumanSpeaker(identity) else { return }
            if var state = speakerStates[identity], state.phase == .rawSubscribing {
                state.phase = .split
                speakerStates[identity] = state
                recomputeAndEmit()
            }

        case .rawTrackUnsubscribed:
            break

        case .roomDisconnected:
            handleRoomDisconnected()
        }
    }

    /// Forces immediate fail-closed fallback to `.direct` (`reason: .e2ee`) when E2EE activates.
    public func handleE2EEActivated() {
        isE2EEChannel = true
        fallbackRoomToDirect(reason: .e2ee, markMixerUnhealthy: true)
    }

    /// Marks the mixer healthy again (e.g. if a fresh join token announces `mixed` or healthy mixer).
    public func handleMixerBecameHealthy() {
        guard !isE2EEChannel, serverSupportsAudioMix else { return }
        isMixerHealthy = true
        if effectiveMode == .direct && effectiveReason == .mixerUnavailable {
            effectiveReason = .clientOverride
        }
        recomputeAndEmit()
    }

    /// Confirms that the local raw track for `identity` has been muted and unsubscribed
    /// (anti-double-audio fold step 1 complete) so `PUT { split: false }` may now be sent.
    public func confirmRawTrackUnsubscribedForFold(identity: String) {
        guard isValidHumanSpeaker(identity),
              activeChannelID != nil,
              effectiveMode == .mixed else {
            return
        }
        guard var state = speakerStates[identity], state.phase == .foldRequested else {
            return
        }

        // If the user re-requested split while unsubscribe was in flight, pivot cleanly into splitRequested.
        if desiredSplit(for: identity) {
            state.phase = .splitRequested
            state.scopedError = nil
            speakerStates[identity] = state
            armSpeakerAckTimeout(for: identity)
            recomputeAndEmit()
            let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: currentSplitRequestSet())
            sendPreferencesPut(
                mode: nil,
                speakers: speakers,
                scopedSplitIdentities: [identity],
                scopedFoldIdentities: [],
                isModeSwitch: nil
            )
            return
        }

        // Raw track is now unsubscribed -> transition to `.foldSyncing` and send PUT { split: false }.
        state.phase = .foldSyncing
        state.scopedError = nil
        speakerStates[identity] = state
        recomputeAndEmit()

        cancelVolumeDebounce()
        let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: currentSplitRequestSet())
        sendPreferencesPut(
            mode: nil,
            speakers: speakers,
            scopedSplitIdentities: [],
            scopedFoldIdentities: [identity],
            isModeSwitch: nil
        )
    }

    /// Manually resets server audio-mix preferences via `DELETE /api/v1/channels/{id}/audio-mix/preferences`.
    public func resetServerPreferences() {
        guard let channelID = activeChannelID, let serverSync else { return }
        let expectedGen = sessionGeneration
        cancelVolumeDebounce()
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            do {
                let response = try await serverSync.deletePreferences(channelID: channelID)
                guard self.sessionGeneration == expectedGen else { return }
                if let response {
                    self.applyServerRevisionMetadata(from: response)
                } else {
                    self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                }
            } catch let error as MumboAPIError where error.isAudioMixEndpointUnavailable {
                guard self.sessionGeneration == expectedGen else { return }
                self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
            } catch {
                // Non-fatal; keep local state consistent.
            }
        }
    }

    // MARK: - Split / Fold Reconciliation (Anti-Double-Audio)

    private func reconcileSpeakerSplit(identity: String) {
        reconcileSpeakerSplits(identities: [identity])
    }

    private func reconcileSpeakerSplits(identities: Set<String>) {
        var newSplitRequests: Set<String> = []
        var foldStarts: [String] = []
        var cancelledPendingSplits: Set<String> = []

        for identity in identities where isValidHumanSpeaker(identity) {
            let wantsSplit = desiredSplit(for: identity)
            let state = speakerStates[identity] ?? SpeakerState()

            if wantsSplit {
                switch state.phase {
                case .mixed, .foldSyncing:
                    var updated = state
                    updated.phase = .splitRequested
                    updated.pendingFoldTargetRevision = nil
                    updated.scopedError = nil
                    speakerStates[identity] = updated
                    newSplitRequests.insert(identity)
                case .foldRequested:
                    // Will pivot to `.splitRequested` once in-flight unsubscribe completes.
                    break
                case .splitRequested, .rawSubscribing, .split:
                    break
                }
            } else {
                switch state.phase {
                case .splitRequested:
                    // Raw track was NEVER subscribed -> cancel split cleanly without touching raw track!
                    var updated = state
                    updated.ackTimeoutToken?.cancel()
                    updated.ackTimeoutToken = nil
                    updated.pendingSplitTargetRevision = nil
                    updated.phase = .mixed
                    updated.scopedError = nil
                    speakerStates[identity] = updated
                    cancelledPendingSplits.insert(identity)
                case .rawSubscribing, .split:
                    // Anti-double-audio: MUST mute local playout & unsubscribe raw track FIRST, before PUT { split: false }.
                    var updated = state
                    updated.ackTimeoutToken?.cancel()
                    updated.ackTimeoutToken = nil
                    updated.pendingSplitTargetRevision = nil
                    updated.phase = .foldRequested
                    updated.scopedError = nil
                    speakerStates[identity] = updated
                    foldStarts.append(identity)
                case .mixed, .foldRequested, .foldSyncing:
                    break
                }
            }
        }

        recomputeAndEmit()

        // Step 1 for folds: mute local playout & unsubscribe raw track BEFORE sending PUT { split: false }.
        for identity in foldStarts.sorted() {
            let expectedGen = sessionGeneration
            if let driver = transportDriver {
                driver.prepareLocalFoldUnsubscribe(identity: identity) { [weak self] in
                    guard let self, self.sessionGeneration == expectedGen else { return }
                    self.confirmRawTrackUnsubscribedForFold(identity: identity)
                }
            } else {
                confirmRawTrackUnsubscribedForFold(identity: identity)
            }
        }

        if !newSplitRequests.isEmpty || !cancelledPendingSplits.isEmpty {
            cancelVolumeDebounce()
            for id in newSplitRequests {
                armSpeakerAckTimeout(for: id)
            }
            let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: currentSplitRequestSet())
            sendPreferencesPut(
                mode: nil,
                speakers: speakers,
                scopedSplitIdentities: newSplitRequests,
                scopedFoldIdentities: [],
                isModeSwitch: nil
            )
        }
    }

    private func requestSplitHandshake(for identity: String) {
        reconcileSpeakerSplit(identity: identity)
    }

    // MARK: - Server Sync & Ack Polling

    private func scheduleVolumeSyncDebounce() {
        cancelVolumeDebounce()
        let expectedGen = sessionGeneration
        volumeDebounceToken = scheduler.schedule(after: volumeDebounceSeconds) { [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            self.volumeDebounceToken = nil
            self.flushDebouncedVolumeSync()
        }
    }

    private func flushDebouncedVolumeSync() {
        guard activeChannelID != nil,
              effectiveMode == .mixed || roomTransition == .switchingToMixed else {
            return
        }
        let splitSet = roomTransition == .switchingToMixed
            ? allDesiredSplitIdentities()
            : currentSplitRequestSet()
        let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: splitSet)
        sendPreferencesPut(
            mode: roomTransition == .switchingToMixed ? .mixed : nil,
            speakers: speakers,
            scopedSplitIdentities: [],
            scopedFoldIdentities: [],
            isModeSwitch: roomTransition == .switchingToMixed ? .mixed : nil
        )
    }

    private func sendPreferencesPut(
        mode: MumboDownlinkAudioMode?,
        speakers: [String: MumboAudioMixSpeakerPreference],
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: MumboDownlinkAudioMode?
    ) {
        guard let channelID = activeChannelID, let serverSync else {
            return
        }
        let expectedGen = sessionGeneration
        let update = MumboAudioMixPreferencesUpdate(mode: mode, speakers: speakers)
        syncedServerSpeakerKeys = Set(speakers.keys)

        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            do {
                let response = try await serverSync.putPreferences(channelID: channelID, update: update)
                guard self.sessionGeneration == expectedGen else { return }
                guard let response else {
                    // Missing/disabled endpoint (404/501) -> silent direct fallback, no user-visible hard error.
                    self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                    return
                }
                self.handleServerPutSuccess(
                    response,
                    scopedSplitIdentities: scopedSplitIdentities,
                    scopedFoldIdentities: scopedFoldIdentities,
                    isModeSwitch: isModeSwitch
                )
            } catch let error as MumboAPIError {
                guard self.sessionGeneration == expectedGen else { return }
                self.handleServerPutFailure(
                    error: error,
                    scopedSplitIdentities: scopedSplitIdentities,
                    scopedFoldIdentities: scopedFoldIdentities,
                    isModeSwitch: isModeSwitch
                )
            } catch {
                guard self.sessionGeneration == expectedGen else { return }
                self.handleServerPutFailure(
                    error: error,
                    scopedSplitIdentities: scopedSplitIdentities,
                    scopedFoldIdentities: scopedFoldIdentities,
                    isModeSwitch: isModeSwitch
                )
            }
        }
    }

    private func handleServerPutSuccess(
        _ response: MumboAudioMixPreferences,
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: MumboDownlinkAudioMode?
    ) {
        applyServerRevisionMetadata(from: response)

        if response.reason == .e2ee {
            isE2EEChannel = true
            fallbackRoomToDirect(reason: .e2ee, markMixerUnhealthy: true)
            return
        }
        if response.reason == .mixerUnavailable || response.syncState == .unavailable {
            if isModeSwitch == .mixed || effectiveMode == .mixed {
                fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                return
            }
        }

        if isModeSwitch == .mixed, roomTransition == .switchingToMixed {
            let targetRev = max(pendingModeSwitchTargetRevision ?? 0, response.revision)
            pendingModeSwitchTargetRevision = targetRev
            if latestAppliedRevision >= targetRev {
                tryCompleteModeSwitchToMixed()
            } else {
                scheduleAckPollIfNeeded()
            }
            recomputeAndEmit()
            return
        }

        if isModeSwitch == .direct {
            recomputeAndEmit()
            return
        }

        for id in scopedSplitIdentities {
            if var state = speakerStates[id], state.phase == .splitRequested {
                state.pendingSplitTargetRevision = max(state.pendingSplitTargetRevision ?? 0, response.revision)
                speakerStates[id] = state
            }
        }
        for id in scopedFoldIdentities {
            if var state = speakerStates[id], state.phase == .foldSyncing {
                state.pendingFoldTargetRevision = max(state.pendingFoldTargetRevision ?? 0, response.revision)
                speakerStates[id] = state
            }
        }

        processAckProgress()
        scheduleAckPollIfNeeded()
        recomputeAndEmit()
    }

    private func handleServerPutFailure(
        error: Error,
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: MumboDownlinkAudioMode?
    ) {
        if let apiError = error as? MumboAPIError {
            if apiError.isAudioMixEndpointUnavailable {
                fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                return
            }
            if apiError.isAudioMixE2EEForbidden {
                isE2EEChannel = true
                fallbackRoomToDirect(reason: .e2ee, markMixerUnhealthy: true)
                return
            }
        }

        if isModeSwitch == .mixed, roomTransition == .switchingToMixed {
            // Stay cleanly in direct mode with zero dropped audio.
            cancelModeSwitchTimeout()
            cancelAckPoll()
            roomTransition = .idle
            pendingModeSwitchTargetRevision = nil
            isMixTrackSubscribed = false
            effectiveMode = .direct
            effectiveReason = isE2EEChannel ? .e2ee : (isMixerHealthy ? .clientOverride : .mixerUnavailable)
            recomputeAndEmit()
            return
        }

        // Amendment #5: Strictly scope single-speaker split failures to the affected speaker(s).
        // Never subscribe the raw track (zero double audio) and NEVER drag the whole room to `.direct`.
        if !scopedSplitIdentities.isEmpty {
            let reasonText = "Could not split track from server mix."
            for id in scopedSplitIdentities {
                if var state = speakerStates[id], state.phase == .splitRequested {
                    state.ackTimeoutToken?.cancel()
                    state.ackTimeoutToken = nil
                    state.pendingSplitTargetRevision = nil
                    state.phase = .mixed
                    state.scopedError = reasonText
                    speakerStates[id] = state
                    onScopedSpeakerFailure?(id, reasonText)
                }
            }
            recomputeAndEmit()
            return
        }

        // For fold PUT failure: raw track is already unsubscribed, so zero double audio occurs.
        // Keep the room in mixed mode; next sync will reconcile.
        if !scopedFoldIdentities.isEmpty {
            for id in scopedFoldIdentities {
                if var state = speakerStates[id], state.phase == .foldSyncing {
                    state.pendingFoldTargetRevision = nil
                    state.phase = .mixed
                    speakerStates[id] = state
                }
            }
            recomputeAndEmit()
        }
    }

    private func applyServerRevisionMetadata(from response: MumboAudioMixPreferences) {
        // Monotonic non-contiguous revisions (ADR-0009 §5): ignore regressive stale snapshots.
        if response.revision >= latestKnownRevision {
            latestKnownRevision = response.revision
            latestSyncState = response.syncState
        }
        if response.appliedRevision > latestAppliedRevision {
            latestAppliedRevision = response.appliedRevision
        }
        if latestAppliedRevision >= latestKnownRevision {
            pendingSyncRevisionValue = nil
        } else {
            pendingSyncRevisionValue = latestKnownRevision
        }
    }

    private func processAckProgress() {
        var changed = false
        for (id, var state) in speakerStates {
            if state.phase == .splitRequested,
               let targetRev = state.pendingSplitTargetRevision,
               latestAppliedRevision >= targetRev {
                state.ackTimeoutToken?.cancel()
                state.ackTimeoutToken = nil
                state.pendingSplitTargetRevision = nil
                state.scopedError = nil
                // Server confirmed speaker is excluded from `mumbo-mix:<self>` -> safe to subscribe raw track!
                state.phase = .rawSubscribing
                speakerStates[id] = state
                changed = true
            } else if state.phase == .foldSyncing,
                      let targetRev = state.pendingFoldTargetRevision,
                      latestAppliedRevision >= targetRev {
                state.pendingFoldTargetRevision = nil
                state.scopedError = nil
                state.phase = .mixed
                speakerStates[id] = state
                changed = true
            }
        }

        if roomTransition == .switchingToMixed {
            tryCompleteModeSwitchToMixed()
        } else if changed {
            recomputeAndEmit()
        }
    }

    private func hasPendingAckTargets() -> Bool {
        if roomTransition == .switchingToMixed,
           let target = pendingModeSwitchTargetRevision,
           latestAppliedRevision < target {
            return true
        }
        for state in speakerStates.values {
            if state.phase == .splitRequested,
               let target = state.pendingSplitTargetRevision,
               latestAppliedRevision < target {
                return true
            }
            if state.phase == .foldSyncing,
               let target = state.pendingFoldTargetRevision,
               latestAppliedRevision < target {
                return true
            }
        }
        return false
    }

    private func scheduleAckPollIfNeeded() {
        guard hasPendingAckTargets() else {
            cancelAckPoll()
            return
        }
        guard ackPollToken == nil, !isAckPollInFlight else { return }
        let expectedGen = sessionGeneration
        ackPollToken = scheduler.schedule(after: ackPollIntervalSeconds) { [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            self.ackPollToken = nil
            self.performAckPoll()
        }
    }

    private func performAckPoll() {
        guard let channelID = activeChannelID, let serverSync, hasPendingAckTargets() else {
            return
        }
        let expectedGen = sessionGeneration
        isAckPollInFlight = true
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            defer {
                if self.sessionGeneration == expectedGen {
                    self.isAckPollInFlight = false
                    self.scheduleAckPollIfNeeded()
                }
            }
            do {
                let response = try await serverSync.fetchPreferences(channelID: channelID)
                guard self.sessionGeneration == expectedGen else { return }
                guard let response else {
                    self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                    return
                }
                self.applyServerRevisionMetadata(from: response)
                if response.reason == .e2ee {
                    self.isE2EEChannel = true
                    self.fallbackRoomToDirect(reason: .e2ee, markMixerUnhealthy: true)
                    return
                }
                if response.reason == .mixerUnavailable {
                    self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
                    return
                }
                self.processAckProgress()
                self.recomputeAndEmit()
            } catch let error as MumboAPIError where error.isAudioMixEndpointUnavailable {
                guard self.sessionGeneration == expectedGen else { return }
                self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
            } catch {
                // Transient poll failure: keep waiting until speaker/mode-switch timeout resolves it cleanly.
            }
        }
    }

    // MARK: - Scoped Per-Speaker ACK Timeout & Grace Timers

    private func armSpeakerAckTimeout(for identity: String) {
        guard var state = speakerStates[identity] else { return }
        state.ackTimeoutToken?.cancel()
        let expectedGen = sessionGeneration
        state.ackTimeoutToken = scheduler.schedule(after: speakerAckTimeoutSeconds) { [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            self.handleSpeakerSplitAckTimeout(for: identity)
        }
        speakerStates[identity] = state
    }

    /// Amendment #5: Strictly isolated per-speaker ACK timeout.
    /// Reverts ONLY `identity` back to `.mixed` (raw track remains unsubscribed -> zero double audio),
    /// keeps all other speakers and the room in `.mixed`, and reconciles `split: false` for `identity` on the server.
    private func handleSpeakerSplitAckTimeout(for identity: String) {
        guard activeChannelID != nil,
              effectiveMode == .mixed,
              var state = speakerStates[identity],
              state.phase == .splitRequested else {
            return
        }
        state.ackTimeoutToken = nil
        state.pendingSplitTargetRevision = nil
        state.phase = .mixed
        let message = "Timed out waiting for server mix acknowledgement."
        state.scopedError = message
        speakerStates[identity] = state
        onScopedSpeakerFailure?(identity, message)
        recomputeAndEmit()

        // Reconcile server map so the mixer does not later exclude `identity` after timeout.
        let speakers = buildSpeakerPayloadMap(desiredSplitIdentities: currentSplitRequestSet())
        sendPreferencesPut(
            mode: nil,
            speakers: speakers,
            scopedSplitIdentities: [],
            scopedFoldIdentities: [],
            isModeSwitch: nil
        )
    }

    private func armMixTrackMissingGrace() {
        cancelMixTrackMissingGrace()
        let expectedGen = sessionGeneration
        mixTrackMissingGraceToken = scheduler.schedule(after: mixTrackMissingGraceSeconds) { [weak self] in
            guard let self, self.sessionGeneration == expectedGen else { return }
            self.mixTrackMissingGraceToken = nil
            guard self.effectiveMode == .mixed, !self.isMixTrackSubscribed else { return }
            self.fallbackRoomToDirect(reason: .mixerUnavailable, markMixerUnhealthy: true)
        }
    }

    private func fallbackRoomToDirect(reason: MumboAudioMixReason, markMixerUnhealthy: Bool) {
        cancelAllTimers()
        roomTransition = .idle
        pendingModeSwitchTargetRevision = nil
        isMixTrackSubscribed = false
        if markMixerUnhealthy {
            isMixerHealthy = false
        }
        effectiveMode = .direct
        effectiveReason = isE2EEChannel ? .e2ee : reason
        latestSyncState = (effectiveReason == .e2ee || effectiveReason == .mixerUnavailable) ? .unavailable : .applied
        speakerStates = [:]
        recomputeAndEmit()
    }

    // MARK: - Payload & Status Builders

    private func storeLocalSpeakerPreference(_ pref: ParticipantAudioPreference, for identity: String) {
        if pref.isDefault {
            speakerPreferences.removeValue(forKey: identity)
        } else {
            speakerPreferences[identity] = pref
        }
    }

    /// Split candidates on channel join: active remote participants with manual/plugin split,
    /// plus any identity with an active enabled plugin (even if remote presence hasn't populated yet).
    private func hydrationSplitCandidates() -> Set<String> {
        var result = enabledPluginIdentities
        for id in knownRemoteIdentities where manualSplitIdentities.contains(id) {
            result.insert(id)
        }
        return result
    }

    /// Desired split set for the currently active room (used when completing `direct -> mixed`).
    private func activeDesiredSplitIdentities() -> Set<String> {
        var result = enabledPluginIdentities
        for id in manualSplitIdentities {
            if knownRemoteIdentities.isEmpty || knownRemoteIdentities.contains(id) {
                result.insert(id)
            }
        }
        return result
    }

    /// All persisted manual splits union enabled-plugin splits (sent to server on mode switches
    /// so persisted splits survive `direct -> mixed` even for late-arriving speakers).
    private func allDesiredSplitIdentities() -> Set<String> {
        manualSplitIdentities.union(enabledPluginIdentities)
    }

    /// Speakers whose `split` flag should be `true` in the current Mixed-mode server PUT payload.
    private func currentSplitRequestSet() -> Set<String> {
        var result: Set<String> = []
        for (id, state) in speakerStates {
            switch state.phase {
            case .splitRequested, .rawSubscribing, .split, .foldRequested:
                result.insert(id)
            case .mixed, .foldSyncing:
                break
            }
        }
        return result
    }

    private func buildSpeakerPayloadMap(desiredSplitIdentities: Set<String>) -> [String: MumboAudioMixSpeakerPreference] {
        var keys = Set(speakerPreferences.keys)
        keys.formUnion(desiredSplitIdentities)
        var map: [String: MumboAudioMixSpeakerPreference] = [:]
        for key in keys where isValidHumanSpeaker(key) {
            let pref = speakerPreferences[key] ?? .default
            let isSplit = desiredSplitIdentities.contains(key)
            let entry = MumboAudioMixSpeakerPreference(
                volume: pref.volume,
                muted: pref.isLocallyMuted,
                split: isSplit
            )
            if !entry.isDefault {
                map[key] = entry
            }
        }
        return MumboAudioMixSpeakerPreference.sanitizedSpeakerMap(map, mixerIdentity: mixerIdentity)
    }

    private func recomputeAndEmit() {
        var subscribedRaw: Set<String> = []
        var locallyRouted: Set<String> = []
        var locallyMutedForFold: Set<String> = []
        var pendingSplits: Set<String> = []
        var failedSplits: [String: String] = [:]

        if effectiveMode == .mixed {
            for (id, state) in speakerStates {
                switch state.phase {
                case .rawSubscribing, .split:
                    subscribedRaw.insert(id)
                    locallyRouted.insert(id)
                case .foldRequested:
                    locallyRouted.insert(id)
                    locallyMutedForFold.insert(id)
                    pendingSplits.insert(id)
                case .splitRequested, .foldSyncing:
                    pendingSplits.insert(id)
                case .mixed:
                    break
                }
                if let err = state.scopedError {
                    failedSplits[id] = err
                }
            }
        } else {
            locallyRouted = knownRemoteIdentities
        }

        let isMixedEffective = (effectiveMode == .mixed)
        let status = MumboAudioMixStatus(
            mode: effectiveMode,
            reason: effectiveReason,
            mixerIdentity: mixerIdentity,
            mixTrackName: mixTrackName,
            sampleRateHz: sampleRateHz,
            channels: channels,
            mixedTrackCount: isMixedEffective ? 1 : 0,
            splitCount: isMixedEffective ? subscribedRaw.count : 0,
            directTrackCount: isMixedEffective ? 0 : knownRemoteIdentities.count,
            splitIdentities: subscribedRaw,
            pendingSplitIdentities: pendingSplits,
            failedSplitIdentities: failedSplits,
            isModeSwitchInFlight: roomTransition != .idle,
            syncState: latestSyncState,
            revision: latestKnownRevision,
            appliedRevision: latestAppliedRevision,
            isMixerHealthy: isMixerHealthy,
            serverSupportsAudioMix: serverSupportsAudioMix,
            isE2EEChannel: isE2EEChannel
        )

        let routing = MumboDownlinkAudioRouting(
            mode: effectiveMode,
            reason: effectiveReason,
            mixerIdentity: mixerIdentity,
            mixTrackName: mixTrackName,
            subscribedRawIdentities: subscribedRaw,
            locallyRoutedIdentities: locallyRouted,
            locallyMutedForFoldIdentities: locallyMutedForFold,
            subscribeMixTrack: isMixedEffective || roomTransition == .switchingToMixed,
            muteMixTrackPlayout: roomTransition == .switchingToMixed,
            status: status
        )

        let statusChanged = (status != currentStatus)
        let routingChanged = (routing != currentRouting)
        currentStatus = status
        currentRouting = routing

        if routingChanged {
            transportDriver?.applyDownlinkAudioRouting(routing)
            onRoutingChange?(routing)
        }
        if statusChanged {
            onStatusChange?(status)
        }
    }

    // MARK: - Sanitization & Timers

    private func isValidHumanSpeaker(_ identity: String) -> Bool {
        MumboAudioMixSpeakerPreference.isValidSpeakerKey(identity, mixerIdentity: mixerIdentity)
    }

    private func sanitizeIdentities(_ raw: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for id in raw {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidHumanSpeaker(trimmed) {
                result.insert(trimmed)
            }
        }
        return result
    }

    private func sanitizeAudioPreferences(
        _ raw: [String: ParticipantAudioPreference]
    ) -> [String: ParticipantAudioPreference] {
        var result: [String: ParticipantAudioPreference] = [:]
        for (id, pref) in raw {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidHumanSpeaker(trimmed), !pref.isDefault else { continue }
            result[trimmed] = pref
        }
        return result
    }

    private func cancelVolumeDebounce() {
        volumeDebounceToken?.cancel()
        volumeDebounceToken = nil
    }

    private func cancelAckPoll() {
        ackPollToken?.cancel()
        ackPollToken = nil
    }

    private func cancelModeSwitchTimeout() {
        modeSwitchTimeoutToken?.cancel()
        modeSwitchTimeoutToken = nil
    }

    private func cancelMixTrackMissingGrace() {
        mixTrackMissingGraceToken?.cancel()
        mixTrackMissingGraceToken = nil
    }

    private func cancelAllSpeakerAckTimeouts() {
        for id in speakerStates.keys {
            speakerStates[id]?.ackTimeoutToken?.cancel()
            speakerStates[id]?.ackTimeoutToken = nil
        }
    }

    private func cancelAllTimers() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()
        cancelAllSpeakerAckTimeouts()
    }
}
