import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Evaluation snapshot produced by `MumboStartupCrashGuard`.
///
/// Keychain preservation invariant: crash-loop detection and Safe Mode recovery
/// MUST NEVER delete Keychain credentials or invoke `logoutAndClearCredentials()`.
public struct MumboStartupCrashGuardSnapshot: Equatable, Sendable {
    public let shouldEnterSafeMode: Bool
    public let uncleanExitCount: Int
    public let threshold: Int
    public let stabilityWindowSeconds: TimeInterval
    public let lastUncleanLaunchAgeSeconds: TimeInterval?
    public let preservesKeychainCredentials: Bool

    public init(
        shouldEnterSafeMode: Bool,
        uncleanExitCount: Int,
        threshold: Int = MumboStartupCrashGuard.defaultUncleanExitThreshold,
        stabilityWindowSeconds: TimeInterval = MumboStartupCrashGuard.defaultStabilityWindowSeconds,
        lastUncleanLaunchAgeSeconds: TimeInterval? = nil,
        preservesKeychainCredentials: Bool = true
    ) {
        self.shouldEnterSafeMode = shouldEnterSafeMode
        self.uncleanExitCount = max(0, uncleanExitCount)
        self.threshold = max(1, threshold)
        self.stabilityWindowSeconds = max(1, stabilityWindowSeconds)
        self.lastUncleanLaunchAgeSeconds = lastUncleanLaunchAgeSeconds
        self.preservesKeychainCredentials = preservesKeychainCredentials
    }
}

/// Combined startup recovery context uniting the general crash-loop guard,
/// the existing Audio Rack safe-mode store, and an optional redacted crash breadcrumb.
public struct MumboSafeModeRecoveryContext: Equatable, Sendable {
    public let crashGuard: MumboStartupCrashGuardSnapshot
    public let audioRack: MumboAudioPluginStartupRecoveryContext
    public let lastCrashBreadcrumb: MumboCrashBreadcrumb?

    public init(
        crashGuard: MumboStartupCrashGuardSnapshot,
        audioRack: MumboAudioPluginStartupRecoveryContext,
        lastCrashBreadcrumb: MumboCrashBreadcrumb? = nil
    ) {
        self.crashGuard = crashGuard
        self.audioRack = audioRack
        self.lastCrashBreadcrumb = lastCrashBreadcrumb?.redacted()
    }

    public var shouldOfferSafeMode: Bool {
        crashGuard.shouldEnterSafeMode || audioRack.shouldOfferSafeMode
    }

    public var pendingTrackKeys: [String] {
        audioRack.pendingTrackKeys
    }

    public var preservesKeychainCredentials: Bool {
        crashGuard.preservesKeychainCredentials
    }
}

/// Pure `Foundation` startup crash-loop guard.
///
/// Triggers Safe Mode after `uncleanExitThreshold` (default `2`) consecutive launches
/// exit uncleanly within `stabilityWindowSeconds` (default `15 s`) of startup.
/// Resets cleanly upon graceful termination or once a launch remains alive past the
/// stability window. Corrupt or missing `UserDefaults` values degrade safely without
/// throwing or trapping, and Keychain credentials are never touched.
public final class MumboStartupCrashGuard: @unchecked Sendable {
    public static let defaultUncleanExitCountKey = "mumbo.startupGuard.uncleanExitCount.v1"
    public static let defaultPendingLaunchKey = "mumbo.startupGuard.pendingLaunch.v1"
    public static let defaultLaunchTimestampKey = "mumbo.startupGuard.launchTimestamp.v1"
    public static let defaultUncleanExitThreshold: Int = 2
    public static let defaultStabilityWindowSeconds: TimeInterval = 15

    public static let shared = MumboStartupCrashGuard()

    public let uncleanExitThreshold: Int
    public let stabilityWindowSeconds: TimeInterval

    private let lock = NSLock()
    private let userDefaults: UserDefaults
    private let nowProvider: @Sendable () -> Date
    private let uncleanExitCountKey: String
    private let pendingLaunchKey: String
    private let launchTimestampKey: String
    private let maxStoredCount = 1_000
    private var lastSnapshot: MumboStartupCrashGuardSnapshot

    public init(
        userDefaults: UserDefaults = .standard,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        uncleanExitThreshold: Int = MumboStartupCrashGuard.defaultUncleanExitThreshold,
        stabilityWindowSeconds: TimeInterval = MumboStartupCrashGuard.defaultStabilityWindowSeconds,
        uncleanExitCountKey: String = MumboStartupCrashGuard.defaultUncleanExitCountKey,
        pendingLaunchKey: String = MumboStartupCrashGuard.defaultPendingLaunchKey,
        launchTimestampKey: String = MumboStartupCrashGuard.defaultLaunchTimestampKey
    ) {
        self.userDefaults = userDefaults
        self.nowProvider = nowProvider
        self.uncleanExitThreshold = max(1, uncleanExitThreshold)
        self.stabilityWindowSeconds = max(1, stabilityWindowSeconds)
        self.uncleanExitCountKey = uncleanExitCountKey
        self.pendingLaunchKey = pendingLaunchKey
        self.launchTimestampKey = launchTimestampKey
        self.lastSnapshot = MumboStartupCrashGuardSnapshot(
            shouldEnterSafeMode: false,
            uncleanExitCount: 0,
            threshold: max(1, uncleanExitThreshold),
            stabilityWindowSeconds: max(1, stabilityWindowSeconds),
            lastUncleanLaunchAgeSeconds: nil,
            preservesKeychainCredentials: true
        )
    }

    public var currentUncleanExitCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return readNonNegativeInt(forKey: uncleanExitCountKey) ?? 0
    }

    public func currentSnapshot() -> MumboStartupCrashGuardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return lastSnapshot
    }

    /// Evaluates whether the previous launch exited uncleanly within the stability
    /// window, updates persistent state for the current launch, and returns the
    /// resulting Safe Mode decision.
    @discardableResult
    public func recordLaunch() -> MumboStartupCrashGuardSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let now = nowProvider().timeIntervalSince1970
        let previousCount = readNonNegativeInt(forKey: uncleanExitCountKey) ?? 0
        let wasPending = readBool(forKey: pendingLaunchKey)
        let previousTimestamp = readPositiveFiniteDouble(forKey: launchTimestampKey)

        var newCount = 0
        var lastAge: TimeInterval?

        if wasPending, let previousTimestamp, now.isFinite {
            let elapsed = now - previousTimestamp
            if elapsed >= 0 && elapsed < stabilityWindowSeconds {
                newCount = min(previousCount + 1, maxStoredCount)
                lastAge = elapsed
            } else {
                newCount = 0
                lastAge = nil
            }
        } else {
            // Either clean prior exit, first launch, or corrupt/missing defaults.
            newCount = 0
            lastAge = nil
        }

        userDefaults.set(newCount, forKey: uncleanExitCountKey)
        userDefaults.set(true, forKey: pendingLaunchKey)
        if now.isFinite && now > 0 {
            userDefaults.set(now, forKey: launchTimestampKey)
        } else {
            userDefaults.removeObject(forKey: launchTimestampKey)
        }

        let snapshot = MumboStartupCrashGuardSnapshot(
            shouldEnterSafeMode: newCount >= uncleanExitThreshold,
            uncleanExitCount: newCount,
            threshold: uncleanExitThreshold,
            stabilityWindowSeconds: stabilityWindowSeconds,
            lastUncleanLaunchAgeSeconds: lastAge,
            preservesKeychainCredentials: true
        )
        lastSnapshot = snapshot
        return snapshot
    }

    /// Marks the current launch stable (past `stabilityWindowSeconds`) and resets
    /// the consecutive unclean-exit counter.
    public func markLaunchStabilized() {
        lock.lock()
        defer { lock.unlock() }
        clearPendingAndResetLocked()
    }

    /// Records a graceful application termination and clears pending crash state.
    public func recordCleanTermination() {
        lock.lock()
        defer { lock.unlock() }
        clearPendingAndResetLocked()
    }

    /// Clears the counter and starts a fresh stability window when the user selects
    /// "Continue Normally" from Safe Mode recovery.
    public func acknowledgeAndResetForNormalLaunch() {
        lock.lock()
        defer { lock.unlock() }
        let now = nowProvider().timeIntervalSince1970
        userDefaults.set(0, forKey: uncleanExitCountKey)
        userDefaults.set(true, forKey: pendingLaunchKey)
        if now.isFinite && now > 0 {
            userDefaults.set(now, forKey: launchTimestampKey)
        } else {
            userDefaults.removeObject(forKey: launchTimestampKey)
        }
        lastSnapshot = MumboStartupCrashGuardSnapshot(
            shouldEnterSafeMode: false,
            uncleanExitCount: 0,
            threshold: uncleanExitThreshold,
            stabilityWindowSeconds: stabilityWindowSeconds,
            lastUncleanLaunchAgeSeconds: nil,
            preservesKeychainCredentials: true
        )
    }

    /// Resets crash-loop state when the user enters Safe Mode so troubleshooting
    /// sessions do not re-trigger another crash-loop prompt.
    public func markSafeModeEntered() {
        lock.lock()
        defer { lock.unlock() }
        clearPendingAndResetLocked()
    }

    /// Combines the current crash-guard snapshot with the existing Audio Rack
    /// safe-mode store and an optional redacted crash breadcrumb.
    public func makeRecoveryContext(
        audioRack: MumboAudioPluginStartupRecoveryContext,
        lastCrashBreadcrumb: MumboCrashBreadcrumb? = nil
    ) -> MumboSafeModeRecoveryContext {
        lock.lock()
        let snapshot = lastSnapshot
        lock.unlock()
        return MumboSafeModeRecoveryContext(
            crashGuard: snapshot,
            audioRack: audioRack,
            lastCrashBreadcrumb: lastCrashBreadcrumb
        )
    }

    private func clearPendingAndResetLocked() {
        userDefaults.set(0, forKey: uncleanExitCountKey)
        userDefaults.set(false, forKey: pendingLaunchKey)
        userDefaults.removeObject(forKey: launchTimestampKey)
        lastSnapshot = MumboStartupCrashGuardSnapshot(
            shouldEnterSafeMode: false,
            uncleanExitCount: 0,
            threshold: uncleanExitThreshold,
            stabilityWindowSeconds: stabilityWindowSeconds,
            lastUncleanLaunchAgeSeconds: nil,
            preservesKeychainCredentials: true
        )
    }

    private func isCFBoolean(_ object: Any) -> Bool {
        #if canImport(CoreFoundation)
        let ref = object as AnyObject
        return CFGetTypeID(ref) == CFBooleanGetTypeID()
        #else
        return object is Bool
        #endif
    }

    private func readNonNegativeInt(forKey key: String) -> Int? {
        guard let raw = userDefaults.object(forKey: key), !isCFBoolean(raw) else {
            return nil
        }
        if let intValue = raw as? Int {
            guard intValue >= 0 else { return nil }
            return min(intValue, maxStoredCount)
        }
        if let number = raw as? NSNumber {
            let value = number.doubleValue
            guard value.isFinite, value >= 0 else { return nil }
            let truncated = value.rounded(.towardZero)
            if truncated >= Double(maxStoredCount) {
                return maxStoredCount
            }
            return Int(truncated)
        }
        return nil
    }

    private func readPositiveFiniteDouble(forKey key: String) -> Double? {
        guard let raw = userDefaults.object(forKey: key), !isCFBoolean(raw) else {
            return nil
        }
        guard let number = raw as? NSNumber else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite, value > 0 else { return nil }
        return value
    }

    private func readBool(forKey key: String) -> Bool {
        guard let raw = userDefaults.object(forKey: key), isCFBoolean(raw) else {
            return false
        }
        return (raw as? Bool) ?? false
    }
}
