import Foundation

/// Platform-independent termination decision returned by `MumboMacTerminationCoordinator`.
public enum MumboTerminationDecision: Equatable, Sendable {
    case terminateNow
    case terminateLater
}

/// Thread-safe, offline-testable coordinator for graceful macOS application termination.
///
/// Uses background `DispatchSourceTimer` watchdogs on `watchdogQueue` (never `@MainActor Task.sleep`)
/// so shutdown completes even when async teardown hangs or the main thread deadlocks inside
/// CoreAudio, WebRTC, or AppKit teardown.
public final class MumboMacTerminationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var runSyncCleanup: (() -> Void)?
    private var runAsyncTeardown: (() async -> Void)?
    private let replyToTerminate: @Sendable () -> Void
    private let forceExit: @Sendable () -> Void
    private let softTimeout: TimeInterval
    private let hardTimeout: TimeInterval
    private let watchdogQueue: DispatchQueue

    private var hasStartedTermination = false
    private var hasStartedAsyncTeardown = false
    private var hasReplied = false
    private var hasForceExited = false
    private var hasWillTerminateRun = false
    private var softTimer: DispatchSourceTimer?
    private var hardTimer: DispatchSourceTimer?

    public var isTerminationInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasStartedTermination && !hasReplied && !hasWillTerminateRun
    }

    public init(
        runSyncCleanup: @escaping () -> Void,
        runAsyncTeardown: @escaping () async -> Void,
        replyToTerminate: @escaping @Sendable () -> Void,
        forceExit: @escaping @Sendable () -> Void,
        softTimeout: TimeInterval = 1.2,
        hardTimeout: TimeInterval = 2.5,
        watchdogQueue: DispatchQueue = .global(qos: .userInteractive)
    ) {
        self.runSyncCleanup = runSyncCleanup
        self.runAsyncTeardown = runAsyncTeardown
        self.replyToTerminate = replyToTerminate
        self.forceExit = forceExit
        self.softTimeout = softTimeout.isFinite ? max(0.0, softTimeout) : 0.0
        self.hardTimeout = hardTimeout.isFinite ? max(0.0, hardTimeout) : 0.0
        self.watchdogQueue = watchdogQueue
    }

    deinit {
        cancelTimers()
    }

    /// Evaluates a termination request idempotently across `[X]`, tray Quit, and `⌘Q`.
    public func handleShouldTerminate(needsTeardown: Bool) -> MumboTerminationDecision {
        let syncCleanup: (() -> Void)?
        lock.lock()
        if hasStartedTermination {
            let decision: MumboTerminationDecision = (hasReplied || hasWillTerminateRun)
                ? .terminateNow
                : .terminateLater
            lock.unlock()
            return decision
        }
        hasStartedTermination = true
        if !needsTeardown {
            hasReplied = true
        }
        syncCleanup = runSyncCleanup
        runSyncCleanup = nil
        lock.unlock()

        syncCleanup?()

        guard needsTeardown else {
            return .terminateNow
        }

        let asyncTeardown: (() async -> Void)?
        lock.lock()
        if hasWillTerminateRun {
            runAsyncTeardown = nil
            lock.unlock()
            return .terminateNow
        }
        if hasStartedAsyncTeardown {
            let decision: MumboTerminationDecision = hasReplied ? .terminateNow : .terminateLater
            lock.unlock()
            return decision
        }
        hasStartedAsyncTeardown = true
        asyncTeardown = runAsyncTeardown
        runAsyncTeardown = nil
        let createdSoftTimer = makeSoftTimerLocked()
        let createdHardTimer = makeHardTimerLocked()
        softTimer = createdSoftTimer
        hardTimer = createdHardTimer
        lock.unlock()

        createdSoftTimer.resume()
        createdHardTimer.resume()

        if let asyncTeardown {
            Task { [weak self] in
                await asyncTeardown()
                self?.completeAsyncTeardown()
            }
        } else {
            completeAsyncTeardown()
        }

        return .terminateLater
    }

    /// Cancels both pending watchdog timers when `applicationWillTerminate` runs normally.
    public func markWillTerminate() {
        let timersToCancel: (DispatchSourceTimer?, DispatchSourceTimer?)
        lock.lock()
        hasWillTerminateRun = true
        hasReplied = true
        runSyncCleanup = nil
        runAsyncTeardown = nil
        timersToCancel = (softTimer, hardTimer)
        softTimer = nil
        hardTimer = nil
        lock.unlock()

        timersToCancel.0?.cancel()
        timersToCancel.1?.cancel()
    }

    private func makeSoftTimerLocked() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + softTimeout, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.handleSoftDeadlineFired()
        }
        return timer
    }

    private func makeHardTimerLocked() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + hardTimeout, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.handleHardDeadlineFired()
        }
        return timer
    }

    private func completeAsyncTeardown() {
        let softToCancel: DispatchSourceTimer?
        let shouldReply: Bool
        lock.lock()
        softToCancel = softTimer
        softTimer = nil
        if !hasReplied && !hasWillTerminateRun {
            hasReplied = true
            shouldReply = true
        } else {
            shouldReply = false
        }
        lock.unlock()

        softToCancel?.cancel()
        if shouldReply {
            replyToTerminate()
        }
    }

    private func handleSoftDeadlineFired() {
        let softToCancel: DispatchSourceTimer?
        let shouldReply: Bool
        lock.lock()
        softToCancel = softTimer
        softTimer = nil
        if !hasReplied && !hasWillTerminateRun {
            hasReplied = true
            shouldReply = true
        } else {
            shouldReply = false
        }
        lock.unlock()

        softToCancel?.cancel()
        if shouldReply {
            replyToTerminate()
        }
    }

    private func handleHardDeadlineFired() {
        let timersToCancel: (DispatchSourceTimer?, DispatchSourceTimer?)
        let shouldForceExit: Bool
        lock.lock()
        timersToCancel = (softTimer, hardTimer)
        softTimer = nil
        hardTimer = nil
        if !hasForceExited && !hasWillTerminateRun {
            hasForceExited = true
            shouldForceExit = true
        } else {
            shouldForceExit = false
        }
        lock.unlock()

        timersToCancel.0?.cancel()
        timersToCancel.1?.cancel()
        if shouldForceExit {
            forceExit()
        }
    }

    private func cancelTimers() {
        let timersToCancel: (DispatchSourceTimer?, DispatchSourceTimer?)
        lock.lock()
        timersToCancel = (softTimer, hardTimer)
        softTimer = nil
        hardTimer = nil
        lock.unlock()

        timersToCancel.0?.cancel()
        timersToCancel.1?.cancel()
    }
}
