import Foundation

/// Configuration for bounded exponential backoff with deterministic jitter.
/// All parameters are sanitized on initialization so `delay(forAttempt:jitterUnit:)`
/// always returns a finite value in `[0.0, maxDelaySeconds]`.
public struct MumboReconnectPolicy: Equatable, Sendable {
    public let baseDelaySeconds: TimeInterval
    public let multiplier: Double
    public let maxDelaySeconds: TimeInterval
    public let maxAttempts: Int
    public let jitterFraction: Double

    public static let `default` = MumboReconnectPolicy(
        baseDelaySeconds: 0.5,
        multiplier: 2.0,
        maxDelaySeconds: 30.0,
        maxAttempts: 6,
        jitterFraction: 0.2
    )

    public init(
        baseDelaySeconds: TimeInterval = 0.5,
        multiplier: Double = 2.0,
        maxDelaySeconds: TimeInterval = 30.0,
        maxAttempts: Int = 6,
        jitterFraction: Double = 0.2
    ) {
        let sanitizedBase = baseDelaySeconds.isFinite ? max(0.0, baseDelaySeconds) : 0.0
        let sanitizedMultiplier = multiplier.isFinite ? max(1.0, multiplier) : 1.0
        let sanitizedMax = maxDelaySeconds.isFinite ? max(0.0, maxDelaySeconds) : sanitizedBase
        let sanitizedAttempts = max(0, maxAttempts)
        let sanitizedJitter = jitterFraction.isFinite ? min(1.0, max(0.0, jitterFraction)) : 0.0

        self.baseDelaySeconds = sanitizedBase
        self.multiplier = sanitizedMultiplier
        self.maxDelaySeconds = sanitizedMax
        self.maxAttempts = sanitizedAttempts
        self.jitterFraction = sanitizedJitter
    }

    /// Computes the delay for a 1-based retry `attempt` using an injected `jitterUnit`
    /// clamped to `[0.0, 1.0]` (`0.5` is the zero-offset midpoint; `NaN` falls back to `0.5`).
    /// Never produces negative, non-finite, or overflowing values.
    public func delay(forAttempt attempt: Int, jitterUnit: Double = 0.5) -> TimeInterval {
        guard baseDelaySeconds > 0.0, maxDelaySeconds > 0.0 else {
            return 0.0
        }

        let capped: TimeInterval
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

/// Reason a voice connection ended, separating transient retryable failures
/// from terminal non-retryable terminations.
public enum MumboDisconnectReason: Equatable, Sendable {
    // Transient retryable reasons
    case networkLoss
    case transportTimeout
    case serverUnavailable
    case unexpectedClose(message: String)

    // Terminal non-retryable reasons
    case userInitiated
    case kicked
    case tokenExpiredOrRevoked
    case invalidConfiguration
    case channelFull

    public var isRetryable: Bool {
        switch self {
        case .networkLoss, .transportTimeout, .serverUnavailable, .unexpectedClose:
            return true
        case .userInitiated, .kicked, .tokenExpiredOrRevoked, .invalidConfiguration, .channelFull:
            return false
        }
    }
}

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
    case exhausted(lastReason: MumboDisconnectReason, totalAttempts: Int)
}

/// Side-effect command returned by `MumboConnectionRecoveryMachine` transitions.
/// Callers execute scheduling, connection attempts, cancellation, or error surfacing externally.
public enum MumboRecoveryEffect: Equatable, Sendable {
    case none
    case cancelPendingRetry
    case scheduleRetry(delaySeconds: TimeInterval, attempt: Int, generation: UInt64)
    case attemptConnect(attempt: Int, generation: UInt64)
    case surfaceTerminalFailure(reason: MumboDisconnectReason)
}

/// Non-sensitive snapshot describing which channel and audio flags to restore after reconnecting.
/// Intentionally excludes raw JWTs, secrets, and credentials.
public struct MumboSessionRestoreTarget: Codable, Equatable, Sendable {
    public let canonicalServerURL: String
    public let channelID: String
    public let displayName: String
    public let wasMuted: Bool
    public let wasDeafened: Bool

    public init(
        canonicalServerURL: String,
        channelID: String,
        displayName: String,
        wasMuted: Bool = false,
        wasDeafened: Bool = false
    ) {
        self.canonicalServerURL = canonicalServerURL
        self.channelID = channelID
        self.displayName = displayName
        self.wasMuted = wasMuted
        self.wasDeafened = wasDeafened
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
    /// Last retryable disconnect reason preserved while paused offline.
    private var pendingOfflineReason: MumboDisconnectReason?

    public init(policy: MumboReconnectPolicy = .default) {
        self.policy = policy
    }

    /// Starts a fresh initial connection attempt (`attempt == 0`) on a new generation.
    @discardableResult
    public mutating func beginConnect() -> MumboRecoveryEffect {
        currentGeneration &+= 1
        attemptsUsed = 0
        pendingOfflineReason = nil
        state = .connecting(attempt: 0, generation: currentGeneration)
        return .attemptConnect(attempt: 0, generation: currentGeneration)
    }

    /// Records a successful connection for `generation`, resetting the retry budget.
    @discardableResult
    public mutating func didConnect(roomName: String, generation: UInt64) -> MumboRecoveryEffect {
        guard generation == currentGeneration else { return .none }

        switch state {
        case .idle, .exhausted:
            return .none
        case .reconnecting:
            attemptsUsed = 0
            pendingOfflineReason = nil
            state = .connected(roomName: roomName, generation: currentGeneration)
            return .cancelPendingRetry
        case .connecting, .connected, .pausedOffline:
            attemptsUsed = 0
            pendingOfflineReason = nil
            state = .connected(roomName: roomName, generation: currentGeneration)
            return .none
        }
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
        jitterUnit: Double = 0.5
    ) -> MumboRecoveryEffect {
        guard generation == currentGeneration else { return .none }

        switch state {
        case .idle, .exhausted:
            return .none
        case .connecting, .connected, .reconnecting, .pausedOffline:
            break
        }

        if reason == .userInitiated {
            currentGeneration &+= 1
            attemptsUsed = 0
            pendingOfflineReason = nil
            state = .idle
            return .cancelPendingRetry
        }

        if !reason.isRetryable {
            let total = attemptsUsed
            currentGeneration &+= 1
            pendingOfflineReason = nil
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

    /// Cancels active or pending recovery due to explicit user action.
    @discardableResult
    public mutating func cancelByUser() -> MumboRecoveryEffect {
        let shouldEmitCancel: Bool
        switch state {
        case .idle:
            return .none
        case .exhausted:
            shouldEmitCancel = false
        case .connecting, .connected, .reconnecting, .pausedOffline:
            shouldEmitCancel = true
        }

        currentGeneration &+= 1
        attemptsUsed = 0
        pendingOfflineReason = nil
        state = .idle
        return shouldEmitCancel ? .cancelPendingRetry : .none
    }
}
