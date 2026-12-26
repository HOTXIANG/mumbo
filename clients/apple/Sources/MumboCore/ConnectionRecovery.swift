import Foundation
#if canImport(Network)
import Network
#endif

/// Configuration for bounded exponential backoff (or explicit long-disconnect stages)
/// with deterministic jitter and stability-window budget reset.
/// All parameters are sanitized on initialization so `delay(forAttempt:jitterUnit:)`
/// always returns a finite value in `[0.0, maxDelaySeconds]`.
public struct MumboReconnectPolicy: Equatable, Sendable {
    public let baseDelaySeconds: TimeInterval
    public let multiplier: Double
    public let maxDelaySeconds: TimeInterval
    public let maxAttempts: Int
    public let jitterFraction: Double
    /// Optional explicit per-attempt cooling stages (1-based index, clamped to last element).
    public let stageDelaysSeconds: [TimeInterval]?
    /// Minimum duration a connection must remain established before resetting retry failure count.
    public let stableConnectionResetSeconds: TimeInterval

    public static let `default` = MumboReconnectPolicy(
        baseDelaySeconds: 0.5,
        multiplier: 2.0,
        maxDelaySeconds: 30.0,
        maxAttempts: 6,
        jitterFraction: 0.2
    )

    /// NeoMumble-aligned long-disconnect cooling ladder (`5/15/30/60/120/300s`, `±15%` jitter, `60s` stability reset).
    public static let longDisconnect = MumboReconnectPolicy(
        baseDelaySeconds: 5.0,
        multiplier: 2.0,
        maxDelaySeconds: 300.0,
        maxAttempts: 6,
        jitterFraction: 0.15,
        stageDelaysSeconds: [5.0, 15.0, 30.0, 60.0, 120.0, 300.0],
        stableConnectionResetSeconds: 60.0
    )

    public init(
        baseDelaySeconds: TimeInterval = 0.5,
        multiplier: Double = 2.0,
        maxDelaySeconds: TimeInterval = 30.0,
        maxAttempts: Int = 6,
        jitterFraction: Double = 0.2,
        stageDelaysSeconds: [TimeInterval]? = nil,
        stableConnectionResetSeconds: TimeInterval = 60.0
    ) {
        let sanitizedBase = baseDelaySeconds.isFinite ? max(0.0, baseDelaySeconds) : 0.0
        let sanitizedMultiplier = multiplier.isFinite ? max(1.0, multiplier) : 1.0
        let sanitizedMax = maxDelaySeconds.isFinite ? max(0.0, maxDelaySeconds) : sanitizedBase
        let sanitizedAttempts = max(0, maxAttempts)
        let sanitizedJitter = jitterFraction.isFinite ? min(1.0, max(0.0, jitterFraction)) : 0.0
        let sanitizedStages: [TimeInterval]? = stageDelaysSeconds.flatMap { raw in
            let cleaned = raw.filter(\.isFinite).map { max(0.0, $0) }
            return cleaned.isEmpty ? nil : cleaned
        }
        let sanitizedStableReset = stableConnectionResetSeconds.isFinite ? max(0.0, stableConnectionResetSeconds) : 0.0

        self.baseDelaySeconds = sanitizedBase
        self.multiplier = sanitizedMultiplier
        self.maxDelaySeconds = sanitizedMax
        self.maxAttempts = sanitizedAttempts
        self.jitterFraction = sanitizedJitter
        self.stageDelaysSeconds = sanitizedStages
        self.stableConnectionResetSeconds = sanitizedStableReset
    }

    /// Computes the delay for a 1-based retry `attempt` using an injected `jitterUnit`
    /// clamped to `[0.0, 1.0]` (`0.5` is the zero-offset midpoint; `NaN` falls back to `0.5`).
    /// Never produces negative, non-finite, or overflowing values.
    public func delay(forAttempt attempt: Int, jitterUnit: Double = 0.5) -> TimeInterval {
        guard maxDelaySeconds > 0.0 else {
            return 0.0
        }

        let capped: TimeInterval
        if let stages = stageDelaysSeconds, !stages.isEmpty {
            let idx = min(stages.count - 1, max(0, attempt - 1))
            capped = min(maxDelaySeconds, max(0.0, stages[idx]))
        } else {
            guard baseDelaySeconds > 0.0 else {
                return 0.0
            }
            if attempt <= 1 || multiplier <= 1.0 {
                capped = min(baseDelaySeconds, maxDelaySeconds)
            } else {
                let exponent = Double(attempt - 1)
                let factor = pow(multiplier, exponent)
                if !factor.isFinite {
                    capped = maxDelaySeconds
                } else {
                    let scaled = baseDelaySeconds * factor
                    if !scaled.isFinite || scaled >= maxDelaySeconds {
                        capped = maxDelaySeconds
                    } else {
                        capped = max(0.0, scaled)
                    }
                }
            }
        }

        let clampedUnit = Self.clampJitterUnit(jitterUnit)
        let centered = (clampedUnit * 2.0) - 1.0
        let jittered = capped * (1.0 + (centered * jitterFraction))
        guard jittered.isFinite else {
            return maxDelaySeconds
        }
        return min(maxDelaySeconds, max(0.0, jittered))
    }

    private static func clampJitterUnit(_ raw: Double) -> Double {
        if raw.isNaN { return 0.5 }
        if raw <= 0.0 { return 0.0 }
        if raw >= 1.0 { return 1.0 }
        return raw
    }
}

/// Independent lifecycle state for the Go control plane (HTTP/SSE).
public enum ControlPlaneState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int, nextRetryAt: Date?)

    public var label: String {
        switch self {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reconnecting: return "reconnecting"
        }
    }

    public func jsonValue(formatter: ISO8601DateFormatter = ISO8601DateFormatter()) -> JSONValue {
        switch self {
        case .disconnected, .connecting, .connected:
            return .object(["status": .string(label)])
        case let .reconnecting(attempt, nextRetryAt):
            var dict: [String: JSONValue] = [
                "status": .string(label),
                "attempt": .int(attempt)
            ]
            dict["next_retry_at"] = nextRetryAt.map { .string(formatter.string(from: $0)) } ?? .null
            return .object(dict)
        }
    }
}

/// Independent lifecycle state for the LiveKit SFU media plane (WebRTC).
public enum MediaPlaneState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case sdkReconnecting
    case refreshingToken
    case reconnecting(attempt: Int, nextRetryAt: Date?)

    public var isVoiceActive: Bool {
        switch self {
        case .connected, .sdkReconnecting:
            return true
        case .disconnected, .connecting, .refreshingToken, .reconnecting:
            return false
        }
    }

    public var label: String {
        switch self {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .sdkReconnecting: return "sdk_reconnecting"
        case .refreshingToken: return "refreshing_token"
        case .reconnecting: return "reconnecting"
        }
    }

    public func jsonValue(formatter: ISO8601DateFormatter = ISO8601DateFormatter()) -> JSONValue {
        switch self {
        case .disconnected, .connecting, .connected, .sdkReconnecting, .refreshingToken:
            return .object(["status": .string(label)])
        case let .reconnecting(attempt, nextRetryAt):
            var dict: [String: JSONValue] = [
                "status": .string(label),
                "attempt": .int(attempt)
            ]
            dict["next_retry_at"] = nextRetryAt.map { .string(formatter.string(from: $0)) } ?? .null
            return .object(dict)
        }
    }
}

/// Explicit dual-plane health snapshot separating control plane (HTTP/SSE) from media plane (LiveKit SFU).
public struct DualPlaneConnectionHealth: Equatable, Sendable {
    public let controlPlaneState: ControlPlaneState
    public let mediaPlaneState: MediaPlaneState

    public init(controlPlaneState: ControlPlaneState, mediaPlaneState: MediaPlaneState) {
        self.controlPlaneState = controlPlaneState
        self.mediaPlaneState = mediaPlaneState
    }

    public var isVoiceActive: Bool {
        mediaPlaneState.isVoiceActive
    }

    public var isFullyConnected: Bool {
        controlPlaneState == .connected && mediaPlaneState == .connected
    }

    /// Split-brain A: control plane dropped/reconnecting while voice media stays healthy or SDK-reconnecting.
    public var isControlDownMediaActive: Bool {
        controlPlaneState != .connected && mediaPlaneState.isVoiceActive
    }

    /// Split-brain B: control plane healthy while media plane is down or recovering.
    public var isControlUpMediaRecovering: Bool {
        controlPlaneState == .connected && mediaPlaneState != .connected
    }

    /// Both planes are disconnected or recovering simultaneously.
    public var areBothDown: Bool {
        let controlDown: Bool = {
            switch controlPlaneState {
            case .disconnected, .reconnecting: return true
            case .connecting, .connected: return false
            }
        }()
        let mediaDown: Bool = {
            switch mediaPlaneState {
            case .disconnected, .reconnecting, .refreshingToken: return true
            case .connecting, .connected, .sdkReconnecting: return false
            }
        }()
        return controlDown && mediaDown
    }

    public var splitBrainLabel: String {
        if isFullyConnected { return "none" }
        if isControlDownMediaActive { return "control_down_media_active" }
        if isControlUpMediaRecovering { return "control_up_media_recovering" }
        if areBothDown { return "both_down" }
        return "transitioning"
    }
}

/// Four independent monotonic generation counters preventing stale async callbacks
/// from mutating newer connections, streams, or retry schedules.
public struct MumboConnectionGenerations: Equatable, Sendable {
    public private(set) var connectionRequestGeneration: UInt64 = 0
    public private(set) var mediaAttemptGeneration: UInt64 = 0
    public private(set) var controlStreamGeneration: UInt64 = 0
    public private(set) var reconnectGeneration: UInt64 = 0

    public init(
        connectionRequestGeneration: UInt64 = 0,
        mediaAttemptGeneration: UInt64 = 0,
        controlStreamGeneration: UInt64 = 0,
        reconnectGeneration: UInt64 = 0
    ) {
        self.connectionRequestGeneration = connectionRequestGeneration
        self.mediaAttemptGeneration = mediaAttemptGeneration
        self.controlStreamGeneration = controlStreamGeneration
        self.reconnectGeneration = reconnectGeneration
    }

    @discardableResult
    public mutating func nextConnectionRequest() -> UInt64 {
        connectionRequestGeneration &+= 1
        return connectionRequestGeneration
    }

    @discardableResult
    public mutating func nextMediaAttempt() -> UInt64 {
        mediaAttemptGeneration &+= 1
        return mediaAttemptGeneration
    }

    @discardableResult
    public mutating func nextControlStream() -> UInt64 {
        controlStreamGeneration &+= 1
        return controlStreamGeneration
    }

    @discardableResult
    public mutating func nextReconnect() -> UInt64 {
        reconnectGeneration &+= 1
        return reconnectGeneration
    }

    public func matchesConnectionRequest(_ candidate: UInt64) -> Bool {
        candidate == connectionRequestGeneration
    }

    public func matchesMediaAttempt(_ candidate: UInt64) -> Bool {
        candidate == mediaAttemptGeneration
    }

    public func matchesControlStream(_ candidate: UInt64) -> Bool {
        candidate == controlStreamGeneration
    }

    public func matchesReconnect(_ candidate: UInt64) -> Bool {
        candidate == reconnectGeneration
    }
}

/// Reason a voice connection ended, separating transient retryable failures
/// from token-refreshable and terminal non-retryable terminations.
public enum MumboDisconnectReason: Equatable, Sendable {
    // Transient retryable reasons
    case networkLoss
    case transportTimeout
    case serverUnavailable
    case unexpectedClose(message: String)

    // Non-retryable via generic backoff (handled by token refresh, credential unlock wait, or terminal stop)
    case userInitiated
    case kicked
    case tokenExpiredOrRevoked
    case credentialStoreLocked
    case invalidConfiguration
    case channelFull
    case duplicateIdentityRejected

    public var isRetryable: Bool {
        switch self {
        case .networkLoss, .transportTimeout, .serverUnavailable, .unexpectedClose:
            return true
        case .userInitiated, .kicked, .tokenExpiredOrRevoked, .credentialStoreLocked, .invalidConfiguration, .channelFull, .duplicateIdentityRejected:
            return false
        }
    }

    /// True when the client should request a fresh JWT and rejoin the previous channel.
    public var requiresTokenRefresh: Bool {
        self == .tokenExpiredOrRevoked
    }

    /// True when reconnect must pause until platform secure storage unlocks (`errSecInteractionNotAllowed`)
    /// rather than downgrading to anonymous or switching identity.
    public var isDeferredForCredentialUnlock: Bool {
        self == .credentialStoreLocked
    }

    /// True when automatic reconnection must stop immediately.
    public var isTerminalStop: Bool {
        !isRetryable && !requiresTokenRefresh && !isDeferredForCredentialUnlock
    }

    /// Redacted, user-facing explanation for non-user-initiated terminal stops.
    public var userFacingMessage: String? {
        switch self {
        case .userInitiated:
            return nil
        case .kicked:
            return "You were removed from the voice channel."
        case .channelFull:
            return "This voice channel is full."
        case .invalidConfiguration:
            return "Voice connection configuration is invalid."
        case .duplicateIdentityRejected:
            return "This identity is already connected from another session."
        case .tokenExpiredOrRevoked:
            return "Voice session expired; refreshing credentials."
        case .credentialStoreLocked:
            return "Waiting for secure storage to unlock before reconnecting."
        case .networkLoss:
            return "Network connection lost."
        case .transportTimeout:
            return "Voice connection timed out."
        case .serverUnavailable:
            return "Voice server is temporarily unavailable."
        case .unexpectedClose:
            return "Voice connection closed unexpectedly."
        }
    }

    /// Classifies an HTTP/control-plane error code/status into a disconnect reason without leaking tokens.
    public static func classifyControlPlaneError(statusCode: Int, code: String, message: String = "") -> MumboDisconnectReason {
        let lowerCode = code.lowercased()
        let lowerMessage = message.lowercased()
        if statusCode == 409 || lowerCode.contains("identity_in_use") || lowerCode.contains("duplicate_identity") || lowerMessage.contains("identity in use") {
            return .duplicateIdentityRejected
        }
        if statusCode == 401 || lowerCode.contains("token_expired") || lowerCode.contains("unauthorized") {
            return .tokenExpiredOrRevoked
        }
        if lowerCode.contains("channel_full") || lowerMessage.contains("channel is full") || lowerMessage.contains("max users") {
            return .channelFull
        }
        if statusCode == 503 || statusCode == 502 || statusCode == 504 {
            return .serverUnavailable
        }
        if statusCode == 408 {
            return .transportTimeout
        }
        if statusCode == 400 {
            return .invalidConfiguration
        }
        return .unexpectedClose(message: "HTTP \(statusCode)")
    }
}

/// Pure calculator for server-clock-skew-corrected proactive JWT refresh timing.
public struct MumboTokenRefreshSchedule: Equatable, Sendable {
    public static let maxLeadSeconds: TimeInterval = 300.0
    public static let ttlLeadFraction: Double = 0.20

    public let clockOffsetSeconds: TimeInterval
    public let adjustedExpiryDate: Date
    public let remainingTTLSeconds: TimeInterval
    public let refreshAfterSeconds: TimeInterval

    /// Computes proactive refresh delay using `min(remainingTTL * 20%, 5m)`.
    /// Returns `nil` when `expiresAt` cannot be parsed.
    public static func compute(
        expiresAt: String,
        serverTime: String? = nil,
        localNow: Date
    ) -> MumboTokenRefreshSchedule? {
        guard let expiryDate = parseISO8601(expiresAt) else {
            return nil
        }
        let parsedServerTime = serverTime.flatMap(parseISO8601)
        return compute(expiresAt: expiryDate, serverTime: parsedServerTime, localNow: localNow)
    }

    public static func compute(
        expiresAt: Date,
        serverTime: Date? = nil,
        localNow: Date
    ) -> MumboTokenRefreshSchedule {
        let rawOffset = serverTime.map { $0.timeIntervalSince(localNow) } ?? 0.0
        let clockOffset = rawOffset.isFinite ? rawOffset : 0.0
        let adjustedExpiry = expiresAt.addingTimeInterval(-clockOffset)
        let rawRemaining = adjustedExpiry.timeIntervalSince(localNow)
        let remaining = rawRemaining.isFinite ? max(0.0, rawRemaining) : 0.0
        let lead = min(remaining * ttlLeadFraction, maxLeadSeconds)
        let refreshAfter = remaining > 0.0 ? max(0.0, remaining - lead) : 0.0
        return MumboTokenRefreshSchedule(
            clockOffsetSeconds: clockOffset,
            adjustedExpiryDate: adjustedExpiry,
            remainingTTLSeconds: remaining,
            refreshAfterSeconds: refreshAfter
        )
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFractional.date(from: trimmed) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

/// Enforces a minimum cooldown (default `4s`) between repeated transient status toasts.
public struct MumboToastCooldown: Equatable, Sendable {
    public let cooldownSeconds: TimeInterval
    private var lastEmittedByKey: [String: Date] = [:]

    public init(cooldownSeconds: TimeInterval = 4.0) {
        self.cooldownSeconds = cooldownSeconds.isFinite ? max(0.0, cooldownSeconds) : 0.0
    }

    public mutating func shouldEmit(key: String, now: Date) -> Bool {
        if let previous = lastEmittedByKey[key] {
            let elapsed = now.timeIntervalSince(previous)
            if elapsed.isFinite && elapsed >= 0.0 && elapsed < cooldownSeconds {
                return false
            }
        }
        lastEmittedByKey[key] = now
        return true
    }

    public mutating func reset() {
        lastEmittedByKey.removeAll()
    }
}

/// Rate-limits immediate reconnect attempts triggered by network path recovery.
/// Never disconnects active connections on Wi-Fi/cellular interface transitions.
public struct MumboNetworkPathRecoveryGate: Equatable, Sendable {
    public let minTriggerIntervalSeconds: TimeInterval
    private var lastTriggerAt: Date?

    public init(minTriggerIntervalSeconds: TimeInterval = 1.0) {
        self.minTriggerIntervalSeconds = minTriggerIntervalSeconds.isFinite ? max(0.0, minTriggerIntervalSeconds) : 0.0
    }

    /// Returns `true` if a path-restoration signal should cancel a long backoff wait and retry immediately.
    public mutating func shouldTriggerImmediateReconnect(
        isNetworkAvailable: Bool,
        isWaitingToReconnect: Bool,
        now: Date
    ) -> Bool {
        guard isNetworkAvailable, isWaitingToReconnect else { return false }
        if let lastTriggerAt {
            let elapsed = now.timeIntervalSince(lastTriggerAt)
            if elapsed.isFinite && elapsed >= 0.0 && elapsed < minTriggerIntervalSeconds {
                return false
            }
        }
        lastTriggerAt = now
        return true
    }

    public mutating func reset() {
        lastTriggerAt = nil
    }
}

#if canImport(Network)
/// Lightweight `NWPathMonitor` wrapper emitting connectivity availability signals.
/// Path transitions (e.g., Wi-Fi <-> cellular) never tear down existing connections.
public final class MumboNetworkPathObserver: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.mumbo.network-path-observer", qos: .utility)
    private let onAvailabilityChange: @Sendable (Bool) -> Void
    private var isStarted = false
    private let lock = NSLock()

    public init(onAvailabilityChange: @escaping @Sendable (Bool) -> Void) {
        self.onAvailabilityChange = onAvailabilityChange
    }

    public func start() {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        monitor.pathUpdateHandler = { [onAvailabilityChange] path in
            onAvailabilityChange(path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        isStarted = false
        lock.unlock()
        monitor.cancel()
    }

    deinit {
        stop()
    }
}
#endif

/// Explicit lifecycle state of a voice connection with generation tracking.
public enum MumboConnectionLifecycleState: Equatable, Sendable {
    case idle
    case connecting(attempt: Int, generation: UInt64)
    case connected(roomName: String, generation: UInt64)
    case reconnecting(
        attempt: Int,
        nextDelaySeconds: TimeInterval,
        reason: MumboDisconnectReason,
        generation: UInt64
    )
    case pausedOffline(generation: UInt64)
    case pausedCredentialLocked(generation: UInt64)
    case exhausted(lastReason: MumboDisconnectReason, totalAttempts: Int)
}

/// Side-effect command returned by `MumboConnectionRecoveryMachine` transitions.
/// Callers execute scheduling, connection attempts, cancellation, or error surfacing externally.
public enum MumboRecoveryEffect: Equatable, Sendable {
    case none
    case cancelPendingRetry
    case pauseForCredentialUnlock
    case scheduleRetry(delaySeconds: TimeInterval, attempt: Int, generation: UInt64)
    case attemptConnect(attempt: Int, generation: UInt64)
    case surfaceTerminalFailure(reason: MumboDisconnectReason)
}

/// Platform-neutral abstraction over iOS `UIBackgroundTask` retention during reconnect.
/// Drivers MUST end the underlying OS background task **synchronously** inside the OS expiration
/// handler before returning, deduplicate repeated `endTask(id:)` calls for the same identifier,
/// and invoke `onExpiration` synchronously.
public protocol MumboBackgroundTaskDriver: AnyObject, Sendable {
    func beginTask(named name: String, onExpiration: @escaping @Sendable () -> Void) -> UInt64?
    func endTask(id: UInt64)
}

/// Thread-safe controller managing a single retained reconnect background task with:
/// - idempotent `begin()` / `end()`
/// - per-attempt token isolation (prevents stale task `id1` expiration from ending newer task `id2`)
/// - synchronous expiration-during-`beginTask` protection (never writes back an already-expired ID)
/// - automatic cleanup of any leaked task in `deinit`
public final class MumboReconnectBackgroundTaskController: @unchecked Sendable {
    private struct ActiveTask {
        let token: UInt64
        let id: UInt64
    }

    private let driver: (any MumboBackgroundTaskDriver)?
    private let taskName: String
    private let lock = NSLock()
    private var nextToken: UInt64 = 0
    private var pendingToken: UInt64?
    private var expiredPendingToken: UInt64?
    private var activeTask: ActiveTask?

    public init(
        driver: (any MumboBackgroundTaskDriver)?,
        taskName: String = "com.mumbo.voice.reconnect"
    ) {
        self.driver = driver
        self.taskName = taskName
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTask != nil
    }

    public var activeTaskID: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return activeTask?.id
    }

    public func begin() {
        guard let driver else { return }

        lock.lock()
        if activeTask != nil || pendingToken != nil {
            lock.unlock()
            return
        }
        nextToken &+= 1
        let token = nextToken
        pendingToken = token
        expiredPendingToken = nil
        lock.unlock()

        let taskID = driver.beginTask(named: taskName) { [weak self] in
            self?.handleExpiration(forToken: token)
        }

        var idToEndImmediately: UInt64?
        lock.lock()
        let expiredSynchronously = (expiredPendingToken == token)
        let stillPending = (pendingToken == token)
        if expiredSynchronously {
            expiredPendingToken = nil
        }
        if stillPending && !expiredSynchronously {
            pendingToken = nil
            if let taskID {
                activeTask = ActiveTask(token: token, id: taskID)
            }
        } else {
            // Cancelled by concurrent `end()` or expired synchronously inside `beginTask`.
            // Never touch another round's `pendingToken` or overwrite a newer `activeTask`.
            idToEndImmediately = taskID
        }
        lock.unlock()

        if let idToEndImmediately {
            driver.endTask(id: idToEndImmediately)
        }
    }

    public func end() {
        lock.lock()
        let toEnd = activeTask
        activeTask = nil
        pendingToken = nil
        expiredPendingToken = nil
        lock.unlock()

        if let toEnd {
            driver?.endTask(id: toEnd.id)
        }
    }

    private func handleExpiration(forToken token: UInt64) {
        var idToEnd: UInt64?
        lock.lock()
        if activeTask?.token == token {
            idToEnd = activeTask?.id
            activeTask = nil
        } else if pendingToken == token {
            expiredPendingToken = token
            pendingToken = nil
        }
        lock.unlock()

        if let idToEnd {
            driver?.endTask(id: idToEnd)
        }
    }

    deinit {
        end()
    }
}

/// Non-sensitive snapshot describing which channel and audio flags to restore after reconnecting.
/// Intentionally excludes raw JWTs, secrets, and credentials.
public struct MumboSessionRestoreTarget: Codable, Equatable, Sendable {
    public let canonicalServerURL: String
    public let serverKey: String?
    public let identity: String?
    public let channelID: String
    public let displayName: String
    public let wasMuted: Bool
    public let wasDeafened: Bool

    public init(
        canonicalServerURL: String,
        serverKey: String? = nil,
        identity: String? = nil,
        channelID: String,
        displayName: String,
        wasMuted: Bool = false,
        wasDeafened: Bool = false
    ) {
        self.canonicalServerURL = canonicalServerURL
        self.serverKey = serverKey
        self.identity = identity
        self.channelID = channelID
        self.displayName = displayName
        self.wasDeafened = wasDeafened
        // Enforce deafen => mute invariant so restored state is always consistent.
        self.wasMuted = wasMuted || wasDeafened
    }

    public func withAudioIntent(wasMuted: Bool, wasDeafened: Bool) -> MumboSessionRestoreTarget {
        MumboSessionRestoreTarget(
            canonicalServerURL: canonicalServerURL,
            serverKey: serverKey,
            identity: identity,
            channelID: channelID,
            displayName: displayName,
            wasMuted: wasMuted || wasDeafened,
            wasDeafened: wasDeafened
        )
    }
}

/// Non-sensitive persistence store for per-`(server_key, identity)` last channel and mute/deafen intent.
/// Intentionally excludes JWTs, refresh tokens, passwords, and passphrases.
public final class MumboSessionRestoreStore: @unchecked Sendable {
    public static let defaultStorageKey = "mumbo.session.restore.v1"

    private let userDefaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()
    private var entriesByCompositeKey: [String: MumboSessionRestoreTarget]

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = MumboSessionRestoreStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.entriesByCompositeKey = Self.load(from: userDefaults, key: storageKey)
    }

    public static func compositeKey(serverKey: String, identity: String) -> String? {
        let trimmedServer = serverKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty, !trimmedIdentity.isEmpty else { return nil }
        return "\(trimmedServer)\u{0}\(trimmedIdentity)"
    }

    public func load(serverKey: String, identity: String) -> MumboSessionRestoreTarget? {
        guard let key = Self.compositeKey(serverKey: serverKey, identity: identity) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return entriesByCompositeKey[key]
    }

    /// Best-effort lookup by canonical server URL and identity when `server_id` is not yet known
    /// (for example, to launch a speculative join-token request in parallel with `fetchServerInfo()`).
    /// Returns a match only when exactly one entry matches so ambiguous bookmarks fail safe.
    public func load(canonicalServerURL: String, identity: String) -> MumboSessionRestoreTarget? {
        let trimmedURL = canonicalServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedIdentity.isEmpty else { return nil }
        let normalizedKey = ChannelSwitchTransition.normalizedServerOriginKey(for: trimmedURL)
        lock.lock()
        defer { lock.unlock() }
        let matches = entriesByCompositeKey.values.filter { entry in
            guard entry.identity == trimmedIdentity else { return false }
            if let normalizedKey,
               let entryKey = ChannelSwitchTransition.normalizedServerOriginKey(for: entry.canonicalServerURL) {
                return entryKey == normalizedKey
            }
            return entry.canonicalServerURL == trimmedURL
        }
        return matches.count == 1 ? matches.first : nil
    }

    public func save(_ target: MumboSessionRestoreTarget, serverKey: String, identity: String) {
        guard let key = Self.compositeKey(serverKey: serverKey, identity: identity) else {
            return
        }
        let trimmedChannel = target.channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else { return }

        let sanitized = MumboSessionRestoreTarget(
            canonicalServerURL: target.canonicalServerURL,
            serverKey: serverKey.trimmingCharacters(in: .whitespacesAndNewlines),
            identity: identity.trimmingCharacters(in: .whitespacesAndNewlines),
            channelID: trimmedChannel,
            displayName: target.displayName,
            wasMuted: target.wasMuted || target.wasDeafened,
            wasDeafened: target.wasDeafened
        )

        lock.lock()
        entriesByCompositeKey[key] = sanitized
        let snapshot = entriesByCompositeKey
        lock.unlock()
        persist(snapshot)
    }

    public func updateAudioIntent(
        serverKey: String,
        identity: String,
        wasMuted: Bool,
        wasDeafened: Bool,
        fallbackCanonicalServerURL: String = "",
        fallbackChannelID: String = "",
        fallbackDisplayName: String = ""
    ) {
        guard let key = Self.compositeKey(serverKey: serverKey, identity: identity) else {
            return
        }
        lock.lock()
        if let existing = entriesByCompositeKey[key] {
            entriesByCompositeKey[key] = existing.withAudioIntent(
                wasMuted: wasMuted,
                wasDeafened: wasDeafened
            )
            let snapshot = entriesByCompositeKey
            lock.unlock()
            persist(snapshot)
            return
        }
        let trimmedChannel = fallbackChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else {
            lock.unlock()
            return
        }
        entriesByCompositeKey[key] = MumboSessionRestoreTarget(
            canonicalServerURL: fallbackCanonicalServerURL,
            serverKey: serverKey.trimmingCharacters(in: .whitespacesAndNewlines),
            identity: identity.trimmingCharacters(in: .whitespacesAndNewlines),
            channelID: trimmedChannel,
            displayName: fallbackDisplayName,
            wasMuted: wasMuted || wasDeafened,
            wasDeafened: wasDeafened
        )
        let snapshot = entriesByCompositeKey
        lock.unlock()
        persist(snapshot)
    }

    public func remove(serverKey: String, identity: String) {
        guard let key = Self.compositeKey(serverKey: serverKey, identity: identity) else {
            return
        }
        lock.lock()
        entriesByCompositeKey.removeValue(forKey: key)
        let snapshot = entriesByCompositeKey
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: MumboSessionRestoreTarget]) {
        if snapshot.isEmpty {
            userDefaults.removeObject(forKey: storageKey)
            return
        }
        if let data = try? JSONEncoder().encode(snapshot) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func load(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: MumboSessionRestoreTarget] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: MumboSessionRestoreTarget].self, from: data) else {
            return [:]
        }
        var sanitized: [String: MumboSessionRestoreTarget] = [:]
        for (k, target) in decoded {
            let trimmedChannel = target.channelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty, !trimmedChannel.isEmpty else { continue }
            sanitized[k] = MumboSessionRestoreTarget(
                canonicalServerURL: target.canonicalServerURL,
                serverKey: target.serverKey,
                identity: target.identity,
                channelID: trimmedChannel,
                displayName: target.displayName,
                wasMuted: target.wasMuted || target.wasDeafened,
                wasDeafened: target.wasDeafened
            )
        }
        return sanitized
    }
}

/// Unified typed, localized, secret-redacted client error covering control-plane HTTP,
/// auth/ban/policy, LiveKit/WebRTC media, and audio subsystem failures.
public enum MumboClientError: Error, LocalizedError, Equatable, Sendable {
    public enum Category: String, Equatable, Sendable {
        case controlPlane = "control_plane"
        case auth
        case media
        case audio
        case unknown
    }

    // Control plane / HTTP
    case networkUnavailable(message: String)
    case timeout(message: String)
    case serverUnavailable(statusCode: Int?, message: String)
    case controlPlane(statusCode: Int, code: String, message: String)
    case invalidURL(String)
    case decodingFailed(String)

    // Auth / Ban / Policy
    case unauthorized(code: String, message: String)
    case forbidden(code: String, message: String)
    case banned(message: String)
    case kicked(message: String)
    case channelFull(message: String)
    case duplicateIdentity(message: String)
    case credentialStoreLocked

    // LiveKit / Media
    case liveKit(code: String, message: String)
    case mediaConfigurationInvalid(String)
    case e2eeFailure(String)
    case turnRelayUnavailable(String)

    // Audio
    case microphonePermissionDenied
    case microphonePermissionRestricted
    case audioSessionFailed(String)
    case audioDeviceUnavailable(String)

    // Fallback
    case unknown(String)

    private static let streamKeyRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_])(stream[_-]?key)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s&,;\"'<>\])]+)"#
    )

    /// Redacts tokens, JWTs, passwords, passphrases, API secrets, URL credentials, and stream keys.
    public static func redactSecrets(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var redacted = MumboLogRedactor.redactMessage(raw)
        if let regex = streamKeyRegex {
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            redacted = regex.stringByReplacingMatches(
                in: redacted,
                options: [],
                range: range,
                withTemplate: "$1$2\(MumboLogRedactor.redactedValue)"
            )
        }
        return redacted
    }

    public var category: Category {
        switch self {
        case .networkUnavailable, .timeout, .serverUnavailable, .controlPlane, .invalidURL, .decodingFailed:
            return .controlPlane
        case .unauthorized, .forbidden, .banned, .kicked, .channelFull, .duplicateIdentity, .credentialStoreLocked:
            return .auth
        case .liveKit, .mediaConfigurationInvalid, .e2eeFailure, .turnRelayUnavailable:
            return .media
        case .microphonePermissionDenied, .microphonePermissionRestricted, .audioSessionFailed, .audioDeviceUnavailable:
            return .audio
        case .unknown:
            return .unknown
        }
    }

    public var code: String {
        switch self {
        case .networkUnavailable: return "network_unavailable"
        case .timeout: return "timeout"
        case .serverUnavailable: return "server_unavailable"
        case let .controlPlane(_, code, _): return code.isEmpty ? "control_plane_error" : code
        case .invalidURL: return "invalid_url"
        case .decodingFailed: return "decoding_failed"
        case let .unauthorized(code, _): return code.isEmpty ? "unauthorized" : code
        case let .forbidden(code, _): return code.isEmpty ? "forbidden" : code
        case .banned: return "banned"
        case .kicked: return "kicked"
        case .channelFull: return "channel_full"
        case .duplicateIdentity: return "duplicate_identity"
        case .credentialStoreLocked: return "credential_store_locked"
        case let .liveKit(code, _): return code.isEmpty ? "livekit_error" : code
        case .mediaConfigurationInvalid: return "media_config_invalid"
        case .e2eeFailure: return "e2ee_failure"
        case .turnRelayUnavailable: return "turn_relay_unavailable"
        case .microphonePermissionDenied: return "microphone_permission_denied"
        case .microphonePermissionRestricted: return "microphone_permission_restricted"
        case .audioSessionFailed: return "audio_session_failed"
        case .audioDeviceUnavailable: return "audio_device_unavailable"
        case .unknown: return "unknown_error"
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .networkUnavailable, .timeout, .serverUnavailable:
            return true
        case .liveKit, .audioSessionFailed:
            return true
        case .controlPlane, .invalidURL, .decodingFailed,
             .unauthorized, .forbidden, .banned, .kicked,
             .channelFull, .duplicateIdentity, .credentialStoreLocked,
             .mediaConfigurationInvalid, .e2eeFailure, .turnRelayUnavailable,
             .microphonePermissionDenied, .microphonePermissionRestricted,
             .audioDeviceUnavailable, .unknown:
            return false
        }
    }

    public var disconnectReason: MumboDisconnectReason? {
        switch self {
        case .networkUnavailable:
            return .networkLoss
        case .timeout:
            return .transportTimeout
        case .serverUnavailable:
            return .serverUnavailable
        case .unauthorized:
            return .tokenExpiredOrRevoked
        case .credentialStoreLocked:
            return .credentialStoreLocked
        case .kicked, .banned:
            return .kicked
        case .channelFull:
            return .channelFull
        case .duplicateIdentity:
            return .duplicateIdentityRejected
        case .invalidURL, .mediaConfigurationInvalid:
            return .invalidConfiguration
        case let .liveKit(_, message):
            return .unexpectedClose(message: Self.redactSecrets(message))
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        let base: String
        switch self {
        case let .networkUnavailable(message):
            base = message.isEmpty ? "Network connection lost." : message
        case let .timeout(message):
            base = message.isEmpty ? "Connection timed out." : message
        case let .serverUnavailable(statusCode, message):
            if !message.isEmpty {
                base = message
            } else if let statusCode {
                base = "Voice server is temporarily unavailable (HTTP \(statusCode))."
            } else {
                base = "Voice server is temporarily unavailable."
            }
        case let .controlPlane(statusCode, code, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                base = "Server error (HTTP \(statusCode): \(code))."
            } else {
                base = "Server error (HTTP \(statusCode)): \(trimmed)"
            }
        case let .invalidURL(value):
            base = value.isEmpty ? "Invalid server URL." : "Invalid server URL: \(value)"
        case let .decodingFailed(reason):
            base = reason.isEmpty ? "Failed to decode server response." : "Failed to decode server response: \(reason)"
        case let .unauthorized(_, message):
            base = message.isEmpty ? "Session expired or unauthorized. Please sign in again." : message
        case let .forbidden(_, message):
            base = message.isEmpty ? "You do not have permission to perform this action." : message
        case let .banned(message):
            base = message.isEmpty ? "Your account has been banned from this server." : message
        case let .kicked(message):
            base = message.isEmpty ? "You were removed from the voice channel." : message
        case let .channelFull(message):
            base = message.isEmpty ? "This voice channel is full." : message
        case let .duplicateIdentity(message):
            base = message.isEmpty ? "This identity is already connected from another session." : message
        case .credentialStoreLocked:
            base = "Waiting for secure storage to unlock before reconnecting."
        case let .liveKit(_, message):
            base = message.isEmpty ? "Voice media connection failed." : message
        case let .mediaConfigurationInvalid(reason):
            base = reason.isEmpty ? "Voice connection configuration is invalid." : reason
        case let .e2eeFailure(reason):
            base = reason.isEmpty ? "End-to-end encryption error." : reason
        case let .turnRelayUnavailable(reason):
            base = reason.isEmpty ? "TURN relay server is unreachable." : reason
        case .microphonePermissionDenied:
            return MicrophonePermissionError.denied.errorDescription
        case .microphonePermissionRestricted:
            return MicrophonePermissionError.restricted.errorDescription
        case let .audioSessionFailed(reason):
            base = reason.isEmpty ? "Audio session failed." : reason
        case let .audioDeviceUnavailable(reason):
            base = reason.isEmpty ? "Selected audio device is unavailable." : reason
        case let .unknown(message):
            base = message.isEmpty ? "An unexpected error occurred." : message
        }
        let redacted = Self.redactSecrets(base)
        return NSLocalizedString(redacted, comment: "MumboClientError")
    }

    public static func fromControlPlaneError(
        statusCode: Int,
        code: String,
        message: String = ""
    ) -> MumboClientError {
        let lowerCode = code.lowercased()
        let lowerMessage = message.lowercased()
        let safeMessage = redactSecrets(message)

        if lowerCode.contains("banned") || lowerMessage.contains("you are banned") || lowerMessage.contains("user is banned") {
            return .banned(message: safeMessage)
        }
        if statusCode == 409 || lowerCode.contains("identity_in_use") || lowerCode.contains("duplicate_identity") || lowerMessage.contains("identity in use") {
            return .duplicateIdentity(message: safeMessage)
        }
        if lowerCode.contains("channel_full") || lowerMessage.contains("channel is full") || lowerMessage.contains("max users") {
            return .channelFull(message: safeMessage)
        }
        if statusCode == 401 || lowerCode.contains("token_expired") || lowerCode.contains("unauthorized") {
            return .unauthorized(code: code, message: safeMessage)
        }
        if statusCode == 403 {
            return .forbidden(code: code, message: safeMessage)
        }
        if statusCode == 408 {
            return .timeout(message: safeMessage)
        }
        if statusCode == 502 || statusCode == 503 || statusCode == 504 {
            return .serverUnavailable(statusCode: statusCode, message: safeMessage)
        }
        return .controlPlane(statusCode: statusCode, code: code, message: safeMessage)
    }

    public static func fromDisconnectReason(_ reason: MumboDisconnectReason) -> MumboClientError {
        switch reason {
        case .userInitiated:
            return .unknown("")
        case .networkLoss:
            return .networkUnavailable(message: reason.userFacingMessage ?? "")
        case .transportTimeout:
            return .timeout(message: reason.userFacingMessage ?? "")
        case .serverUnavailable:
            return .serverUnavailable(statusCode: nil, message: reason.userFacingMessage ?? "")
        case let .unexpectedClose(message):
            return .liveKit(code: "unexpected_close", message: redactSecrets(message))
        case .kicked:
            return .kicked(message: reason.userFacingMessage ?? "")
        case .tokenExpiredOrRevoked:
            return .unauthorized(code: "token_expired", message: reason.userFacingMessage ?? "")
        case .credentialStoreLocked:
            return .credentialStoreLocked
        case .invalidConfiguration:
            return .mediaConfigurationInvalid(reason.userFacingMessage ?? "")
        case .channelFull:
            return .channelFull(message: reason.userFacingMessage ?? "")
        case .duplicateIdentityRejected:
            return .duplicateIdentity(message: reason.userFacingMessage ?? "")
        }
    }

    public static func from(_ error: Error) -> MumboClientError {
        if let clientError = error as? MumboClientError {
            return clientError
        }
        if let apiError = error as? MumboAPIError {
            switch apiError {
            case let .invalidURL(value):
                return .invalidURL(redactSecrets(value))
            case .invalidResponse:
                return .serverUnavailable(statusCode: nil, message: "Server returned an invalid response.")
            case let .httpError(statusCode, code, message):
                return fromControlPlaneError(statusCode: statusCode, code: code, message: message)
            case let .decodingFailed(reason):
                return .decodingFailed(redactSecrets(reason))
            }
        }
        if let credError = error as? MumboCredentialStoreError {
            if credError.isTransientLock {
                return .credentialStoreLocked
            }
            return .unauthorized(code: "credential_store_error", message: redactSecrets(credError.localizedDescription))
        }
        if let micError = error as? MicrophonePermissionError {
            switch micError {
            case .denied: return .microphonePermissionDenied
            case .restricted: return .microphonePermissionRestricted
            }
        }
        if let audioError = error as? MumboAudioSessionError {
            switch audioError {
            case .microphonePermissionDenied:
                return .microphonePermissionDenied
            case .microphonePermissionRestricted:
                return .microphonePermissionRestricted
            default:
                return .audioSessionFailed(redactSecrets(audioError.localizedDescription))
            }
        }
        if let e2eeError = error as? MumboE2EEError {
            return .e2eeFailure(redactSecrets(e2eeError.localizedDescription))
        }
        if let mediaError = error as? MediaPublishError {
            return .mediaConfigurationInvalid(redactSecrets(mediaError.localizedDescription))
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost, .cannotConnectToHost:
                return .networkUnavailable(message: redactSecrets(urlError.localizedDescription))
            case .timedOut:
                return .timeout(message: redactSecrets(urlError.localizedDescription))
            case .badURL, .unsupportedURL:
                return .invalidURL(redactSecrets(urlError.localizedDescription))
            default:
                return .networkUnavailable(message: redactSecrets(urlError.localizedDescription))
            }
        }
        let safe = redactSecrets(error.localizedDescription)
        let lower = safe.lowercased()
        if lower.contains("relay") || lower.contains("turn") {
            return .turnRelayUnavailable(safe)
        }
        if lower.contains("banned") {
            return .banned(message: safe)
        }
        if lower.contains("timeout") || lower.contains("timed out") {
            return .timeout(message: safe)
        }
        return .unknown(safe)
    }
}

/// Pure, deterministic connection-recovery state machine.
/// Contains no timers, randomness, sleeps, or transport dependencies.
/// Every asynchronous callback (`didConnect`, `didDisconnect`, `retryTimerFired`)
/// is checked against `currentGeneration` and ignored with `.none` when stale.
public struct MumboConnectionRecoveryMachine: Equatable, Sendable {
    public let policy: MumboReconnectPolicy
    public private(set) var state: MumboConnectionLifecycleState = .idle
    public private(set) var currentGeneration: UInt64 = 0

    /// Number of retry attempts that have actually been started (incremented when a retry fires).
    private var attemptsUsed: Int = 0
    /// Timestamp when the current connection entered `.connected` (used when `disconnectedAt` is provided).
    private var connectedAt: Date?
    /// Last retryable disconnect reason preserved while paused offline.
    private var pendingOfflineReason: MumboDisconnectReason?
    /// Last disconnect reason preserved while paused awaiting Keychain unlock.
    private var pendingCredentialLockReason: MumboDisconnectReason?

    public init(policy: MumboReconnectPolicy = .default) {
        self.policy = policy
    }

    /// Starts a fresh initial connection attempt (`attempt == 0`) on a new generation.
    @discardableResult
    public mutating func beginConnect() -> MumboRecoveryEffect {
        currentGeneration &+= 1
        attemptsUsed = 0
        connectedAt = nil
        pendingOfflineReason = nil
        pendingCredentialLockReason = nil
        state = .connecting(attempt: 0, generation: currentGeneration)
        return .attemptConnect(attempt: 0, generation: currentGeneration)
    }

    /// Records a successful connection for `generation`.
    /// When `connectedAt` is omitted, resets the retry budget immediately (legacy behavior).
    /// When `connectedAt` is supplied, the retry budget is preserved until the connection
    /// remains stable for `policy.stableConnectionResetSeconds` (or `resetBudgetIfStable(now:)` runs).
    @discardableResult
    public mutating func didConnect(
        roomName: String,
        generation: UInt64,
        connectedAt: Date? = nil
    ) -> MumboRecoveryEffect {
        guard generation == currentGeneration else { return .none }

        switch state {
        case .idle, .exhausted:
            return .none
        case .reconnecting:
            if let connectedAt {
                self.connectedAt = connectedAt
            } else {
                self.connectedAt = nil
                attemptsUsed = 0
            }
            pendingOfflineReason = nil
            state = .connected(roomName: roomName, generation: currentGeneration)
            return .cancelPendingRetry
        case .connecting, .connected, .pausedOffline, .pausedCredentialLocked:
            if let connectedAt {
                self.connectedAt = connectedAt
            } else {
                self.connectedAt = nil
                attemptsUsed = 0
            }
            pendingOfflineReason = nil
            pendingCredentialLockReason = nil
            state = .connected(roomName: roomName, generation: currentGeneration)
            return .none
        }
    }

    /// Resets failure count once the current connection has stayed alive for `policy.stableConnectionResetSeconds`.
    @discardableResult
    public mutating func resetBudgetIfStable(now: Date) -> Bool {
        guard case .connected = state, let connectedAt else { return false }
        let uptime = now.timeIntervalSince(connectedAt)
        guard uptime.isFinite, uptime >= policy.stableConnectionResetSeconds else { return false }
        let hadFailures = attemptsUsed > 0
        attemptsUsed = 0
        return hadFailures
    }

    /// Processes a disconnect event for `generation`.
    /// - Retryable reasons schedule backoff retries when online, pause when offline,
    ///   or transition to `.exhausted` once `policy.maxAttempts` is reached.
    /// - `.userInitiated` resets to `.idle` with `.cancelPendingRetry`.
    /// - Other non-retryable reasons transition to `.exhausted` with `.surfaceTerminalFailure`.
    @discardableResult
    public mutating func didDisconnect(
        reason: MumboDisconnectReason,
        generation: UInt64,
        isNetworkAvailable: Bool = true,
        jitterUnit: Double = 0.5,
        disconnectedAt: Date? = nil
    ) -> MumboRecoveryEffect {
        guard generation == currentGeneration else { return .none }

        switch state {
        case .idle, .exhausted:
            return .none
        case .connecting, .connected, .reconnecting, .pausedOffline, .pausedCredentialLocked:
            break
        }

        if let disconnectedAt, let connectedAt, case .connected = state {
            let uptime = disconnectedAt.timeIntervalSince(connectedAt)
            if uptime.isFinite && uptime >= policy.stableConnectionResetSeconds {
                attemptsUsed = 0
            }
        }
        self.connectedAt = nil

        if reason == .userInitiated {
            currentGeneration &+= 1
            attemptsUsed = 0
            pendingOfflineReason = nil
            pendingCredentialLockReason = nil
            state = .idle
            return .cancelPendingRetry
        }

        if reason.isDeferredForCredentialUnlock {
            currentGeneration &+= 1
            pendingCredentialLockReason = pendingOfflineReason ?? pendingCredentialLockReason ?? .tokenExpiredOrRevoked
            pendingOfflineReason = nil
            state = .pausedCredentialLocked(generation: currentGeneration)
            return .pauseForCredentialUnlock
        }

        if !reason.isRetryable {
            let total = attemptsUsed
            currentGeneration &+= 1
            pendingOfflineReason = nil
            pendingCredentialLockReason = nil
            state = .exhausted(lastReason: reason, totalAttempts: total)
            return .surfaceTerminalFailure(reason: reason)
        }

        let nextAttempt = attemptsUsed + 1
        guard nextAttempt <= policy.maxAttempts else {
            let total = attemptsUsed
            currentGeneration &+= 1
            pendingOfflineReason = nil
            state = .exhausted(lastReason: reason, totalAttempts: total)
            return .surfaceTerminalFailure(reason: reason)
        }

        currentGeneration &+= 1
        if !isNetworkAvailable {
            pendingOfflineReason = reason
            state = .pausedOffline(generation: currentGeneration)
            return .cancelPendingRetry
        }

        let delay = policy.delay(forAttempt: nextAttempt, jitterUnit: jitterUnit)
        pendingOfflineReason = nil
        state = .reconnecting(
            attempt: nextAttempt,
            nextDelaySeconds: delay,
            reason: reason,
            generation: currentGeneration
        )
        return .scheduleRetry(
            delaySeconds: delay,
            attempt: nextAttempt,
            generation: currentGeneration
        )
    }

    /// Fires a previously scheduled retry timer for `generation`.
    /// Advances to a new generation and emits `.attemptConnect`.
    @discardableResult
    public mutating func retryTimerFired(generation: UInt64) -> MumboRecoveryEffect {
        guard generation == currentGeneration else { return .none }
        guard case let .reconnecting(attempt, _, reason, _) = state else { return .none }

        guard attempt <= policy.maxAttempts else {
            let total = attemptsUsed
            currentGeneration &+= 1
            pendingOfflineReason = nil
            state = .exhausted(lastReason: reason, totalAttempts: total)
            return .surfaceTerminalFailure(reason: reason)
        }

        attemptsUsed = attempt
        connectedAt = nil
        pendingOfflineReason = nil
        currentGeneration &+= 1
        state = .connecting(attempt: attempt, generation: currentGeneration)
        return .attemptConnect(attempt: attempt, generation: currentGeneration)
    }

    /// Updates network availability.
    /// - Going offline while `.reconnecting` cancels the pending retry and enters `.pausedOffline`.
    /// - Returning online while `.pausedOffline` resumes recovery within `policy.maxAttempts`.
    @discardableResult
    public mutating func networkAvailabilityChanged(
        isAvailable: Bool,
        jitterUnit: Double = 0.5
    ) -> MumboRecoveryEffect {
        if !isAvailable {
            guard case let .reconnecting(_, _, reason, _) = state else {
                return .none
            }
            pendingOfflineReason = reason
            currentGeneration &+= 1
            state = .pausedOffline(generation: currentGeneration)
            return .cancelPendingRetry
        }

        guard case .pausedOffline = state else { return .none }
        let reason = pendingOfflineReason ?? .networkLoss
        let nextAttempt = attemptsUsed + 1
        guard nextAttempt <= policy.maxAttempts else {
            let total = attemptsUsed
            currentGeneration &+= 1
            pendingOfflineReason = nil
            state = .exhausted(lastReason: reason, totalAttempts: total)
            return .surfaceTerminalFailure(reason: reason)
        }

        let delay = policy.delay(forAttempt: nextAttempt, jitterUnit: jitterUnit)
        currentGeneration &+= 1
        pendingOfflineReason = nil
        state = .reconnecting(
            attempt: nextAttempt,
            nextDelaySeconds: delay,
            reason: reason,
            generation: currentGeneration
        )
        return .scheduleRetry(
            delaySeconds: delay,
            attempt: nextAttempt,
            generation: currentGeneration
        )
    }

    /// Resumes recovery after platform secure storage unlocks from `.pausedCredentialLocked`.
    /// Preserves the original retry budget and never switches or downgrades identity.
    @discardableResult
    public mutating func credentialStoreUnlocked(
        isNetworkAvailable: Bool = true,
        jitterUnit: Double = 0.5
    ) -> MumboRecoveryEffect {
        guard case .pausedCredentialLocked = state else { return .none }
        let reason = pendingCredentialLockReason ?? .tokenExpiredOrRevoked
        pendingCredentialLockReason = nil
        currentGeneration &+= 1

        if !isNetworkAvailable {
            pendingOfflineReason = reason.isRetryable ? reason : .networkLoss
            state = .pausedOffline(generation: currentGeneration)
            return .cancelPendingRetry
        }

        if reason.requiresTokenRefresh {
            state = .connecting(attempt: attemptsUsed, generation: currentGeneration)
            return .attemptConnect(attempt: attemptsUsed, generation: currentGeneration)
        }

        let nextAttempt = attemptsUsed + 1
        guard nextAttempt <= policy.maxAttempts else {
            let total = attemptsUsed
            state = .exhausted(lastReason: reason, totalAttempts: total)
            return .surfaceTerminalFailure(reason: reason)
        }

        let delay = policy.delay(forAttempt: nextAttempt, jitterUnit: jitterUnit)
        state = .reconnecting(
            attempt: nextAttempt,
            nextDelaySeconds: delay,
            reason: reason,
            generation: currentGeneration
        )
        return .scheduleRetry(
            delaySeconds: delay,
            attempt: nextAttempt,
            generation: currentGeneration
        )
    }

    /// Cancels active or pending recovery due to explicit user action.
    @discardableResult
    public mutating func cancelByUser() -> MumboRecoveryEffect {
        let shouldEmitCancel: Bool
        switch state {
        case .idle:
            return .none
        case .exhausted:
            shouldEmitCancel = false
        case .connecting, .connected, .reconnecting, .pausedOffline, .pausedCredentialLocked:
            shouldEmitCancel = true
        }

        currentGeneration &+= 1
        attemptsUsed = 0
        connectedAt = nil
        pendingOfflineReason = nil
        pendingCredentialLockReason = nil
        state = .idle
        return shouldEmitCancel ? .cancelPendingRetry : .none
    }
}
