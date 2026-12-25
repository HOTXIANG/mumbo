import Foundation
import LiveKit
import MumboCore
#if canImport(OSLog)
import OSLog
#endif

/// Injectable driver abstracting LiveKit `AudioManager`'s always-prepared recording mode
/// so `LiveKitVoiceTransport` and offline unit tests can coordinate warm switches without
/// touching microphone hardware.
@MainActor
public protocol AudioEngineAlwaysPreparedDriver: AnyObject {
    var isRecordingAlwaysPreparedMode: Bool { get }
    func setRecordingAlwaysPreparedMode(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws
}

/// Live driver backed by `LiveKit.AudioManager.shared`.
///
/// Obeys Mumbo's Strict Audio Lifecycle Rule: never accesses `AudioManager.shared`
/// during initialization; only reads/mutates it when an active call requests it.
@MainActor
public final class LiveKitAudioEngineAlwaysPreparedDriver: AudioEngineAlwaysPreparedDriver {
    public init() {}

    public var isRecordingAlwaysPreparedMode: Bool {
        AudioManager.shared.isRecordingAlwaysPreparedMode
    }

    public func setRecordingAlwaysPreparedMode(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws {
        try await AudioManager.shared.setRecordingAlwaysPreparedMode(
            enabled,
            audioProcessingOptions: audioProcessingOptions
        )
    }
}

public enum AudioEngineSwitchMode: String, Sendable, Equatable {
    case cold
    case warm
}

public enum AudioEngineAlwaysPreparedAction: String, Sendable, Equatable {
    case enabled
    case reused
    case disabled
    case skippedStaleGeneration = "skipped_stale_generation"
    case fallbackOnError = "fallback_on_error"
    case unchangedDisabled = "unchanged_disabled"
}

/// Privacy-safe monotonic timing and decision snapshot for a cold connect or warm channel switch.
/// Intentionally contains zero tokens, secrets, participant identities, or credential-bearing URLs.
public struct AudioEngineSwitchDiagnostics: Sendable, Equatable {
    public let mode: AudioEngineSwitchMode
    public let alwaysPreparedAction: AudioEngineAlwaysPreparedAction
    public let prepareMs: Double
    public let connectMs: Double
    public let micPublishMs: Double
    public let totalMs: Double
    public let reusedCaptureOptions: Bool
    public let skippedRackAttach: Bool
    public let skippedNCAttach: Bool

    public init(
        mode: AudioEngineSwitchMode,
        alwaysPreparedAction: AudioEngineAlwaysPreparedAction,
        prepareMs: Double,
        connectMs: Double,
        micPublishMs: Double,
        totalMs: Double,
        reusedCaptureOptions: Bool,
        skippedRackAttach: Bool,
        skippedNCAttach: Bool
    ) {
        self.mode = mode
        self.alwaysPreparedAction = alwaysPreparedAction
        self.prepareMs = prepareMs
        self.connectMs = connectMs
        self.micPublishMs = micPublishMs
        self.totalMs = totalMs
        self.reusedCaptureOptions = reusedCaptureOptions
        self.skippedRackAttach = skippedRackAttach
        self.skippedNCAttach = skippedNCAttach
    }

    public func redactedSummary() -> String {
        String(
            format: "mumbo.audio.switch mode=%@ alwaysPrepared=%@ prepareMs=%.2f connectMs=%.2f micPublishMs=%.2f totalMs=%.2f reusedCaptureOptions=%@ skippedRackAttach=%@ skippedNCAttach=%@",
            mode.rawValue,
            alwaysPreparedAction.rawValue,
            prepareMs,
            connectMs,
            micPublishMs,
            totalMs,
            reusedCaptureOptions ? "true" : "false",
            skippedRackAttach ? "true" : "false",
            skippedNCAttach ? "true" : "false"
        )
    }
}

public enum NoiseCancellationAttachmentDecision: Sendable, Equatable {
    case keepExisting
    case detachOnly
    case detachAndAttach
    case attach
    case none
}

/// Pure planner ensuring `LiveKitNoiseCancellationProcessor` never nests duplicate wrappers.
public enum NoiseCancellationAttachmentPlanner {
    public static func decide(
        isEligible: Bool,
        activeProviderObjectID: ObjectIdentifier?,
        desiredProviderObjectID: ObjectIdentifier?,
        activeProcessorIsInstalledAtHead: Bool
    ) -> NoiseCancellationAttachmentDecision {
        guard isEligible, let desiredProviderObjectID else {
            return activeProviderObjectID != nil ? .detachOnly : .none
        }
        if let activeProviderObjectID {
            if activeProviderObjectID == desiredProviderObjectID && activeProcessorIsInstalledAtHead {
                return .keepExisting
            }
            return .detachAndAttach
        }
        return .attach
    }
}

/// Generation-aware state machine coordinating LiveKit's `setRecordingAlwaysPreparedMode(_:)`
/// lifecycle across cold connects, same-server warm channel switches, error rollbacks, and
/// privacy-safe call exits.
@MainActor
public final class AudioEngineLifecycleCoordinator {
    #if canImport(OSLog)
    private static let logger = Logger(subsystem: "com.mumbo.apple", category: "AudioEngine")
    #endif

    private let driver: any AudioEngineAlwaysPreparedDriver

    public private(set) var isAlwaysPreparedEnabled: Bool = false
    public private(set) var preparedProcessingConfig: AudioProcessingConfig?
    public private(set) var lastPreparedOptions: AudioProcessingOptions?
    public private(set) var activeGeneration: UInt64 = 0
    public private(set) var enableCount: Int = 0
    public private(set) var disableCount: Int = 0
    /// Incremented when `setRecordingAlwaysPreparedMode(true, ...)` must be re-invoked
    /// while already prepared (changed audio processing options) or after an unexpected
    /// drop during an active warm switch.
    public private(set) var restartCount: Int = 0
    public private(set) var lastErrorDescription: String?
    public private(set) var lastDiagnostics: AudioEngineSwitchDiagnostics?

    public var onDiagnostics: ((AudioEngineSwitchDiagnostics) -> Void)?
    public var onWarning: ((String) -> Void)?

    private var desiredEnabled: Bool = false
    private var scheduledDisableTask: Task<Void, Never>?

    public init(driver: any AudioEngineAlwaysPreparedDriver) {
        self.driver = driver
    }

    /// Marks `generation` as the sole owner eligible to mutate `alwaysPrepared`.
    /// Older in-flight or exiting generations become no-ops when attempting teardown.
    public func beginGeneration(_ generation: UInt64) {
        if generation >= activeGeneration {
            activeGeneration = generation
            scheduledDisableTask?.cancel()
            scheduledDisableTask = nil
        }
    }

    /// Pure check for whether `setMicrophone(enabled:captureOptions:publishOptions:)` can
    /// omit redundant explicit options on a same-server warm switch and rely on `roomOptions`.
    public static func shouldReuseCaptureOptions(
        isWarmSwitch: Bool,
        previousConfig: AudioProcessingConfig?,
        nextConfig: AudioProcessingConfig,
        previousPolicyCeilingBps: Int?,
        nextPolicyCeilingBps: Int?
    ) -> Bool {
        guard isWarmSwitch, let previousConfig else { return false }
        return previousConfig == nextConfig && previousPolicyCeilingBps == nextPolicyCeilingBps
    }

    /// Ensures the engine is in the desired always-prepared state for `generation`.
    ///
    /// - When `shouldEnableMic == true`: enables always-prepared mode (or reuses it with zero
    ///   redundant SDK calls when already prepared with equivalent `AudioProcessingOptions`).
    ///   SDK errors (such as `.deviceAccessDenied`) are caught, logged without secrets, and
    ///   reported as `.fallbackOnError` so room join is never blocked.
    /// - When `shouldEnableMic == false`: disables always-prepared mode so microphone hardware
    ///   and the OS privacy indicator remain off.
    @discardableResult
    public func prepareIfNeeded(
        generation: UInt64,
        shouldEnableMic: Bool,
        config: AudioProcessingConfig,
        isWarmSwitch: Bool
    ) async -> AudioEngineAlwaysPreparedAction {
        guard generation == activeGeneration else {
            return .skippedStaleGeneration
        }

        if !shouldEnableMic {
            return await disable(generation: generation, reason: "mic_ineligible")
        }

        let targetOptions = LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: config)
        let wasAlreadyPrepared = isAlwaysPreparedEnabled
        let driverCurrentlyPrepared = driver.isRecordingAlwaysPreparedMode
        desiredEnabled = true

        if wasAlreadyPrepared && driverCurrentlyPrepared && lastPreparedOptions == targetOptions {
            preparedProcessingConfig = config
            return .reused
        }

        // Track a warm-switch restart only when we had already prepared (reconfiguration or
        // external drop while warm switching).
        let isRestart = isWarmSwitch && (wasAlreadyPrepared || lastPreparedOptions != nil)

        do {
            try await driver.setRecordingAlwaysPreparedMode(
                true,
                audioProcessingOptions: targetOptions
            )
        } catch {
            let sanitized = Self.sanitizeErrorDescription(error)
            lastErrorDescription = sanitized
            emitWarning(
                "mumbo.audio.alwaysPrepared action=fallback_on_error mode=\(isWarmSwitch ? "warm" : "cold") error=\(sanitized)"
            )
            // If superseded while awaiting, do not mutate ownership state belonging to a newer generation.
            guard generation == activeGeneration else {
                return .skippedStaleGeneration
            }
            if !driver.isRecordingAlwaysPreparedMode {
                isAlwaysPreparedEnabled = false
                preparedProcessingConfig = nil
                lastPreparedOptions = nil
            }
            return .fallbackOnError
        }

        // Privacy safety belt: if a newer disconnect/idle generation took over while enabling
        // was in flight and expects alwaysPrepared == false, immediately roll back the dangling enable.
        guard generation == activeGeneration else {
            if !desiredEnabled && driver.isRecordingAlwaysPreparedMode {
                try? await driver.setRecordingAlwaysPreparedMode(false, audioProcessingOptions: nil)
            }
            return .skippedStaleGeneration
        }

        lastErrorDescription = nil
        isAlwaysPreparedEnabled = true
        preparedProcessingConfig = config
        lastPreparedOptions = targetOptions
        enableCount += 1
        if isRestart {
            restartCount += 1
        }
        return .enabled
    }

    /// Disables always-prepared recording mode if `generation` is still the active owner.
    /// Guarantees microphone hardware and the OS privacy indicator turn off on every call exit.
    @discardableResult
    public func disable(
        generation: UInt64,
        reason: String
    ) async -> AudioEngineAlwaysPreparedAction {
        guard generation == activeGeneration else {
            return .skippedStaleGeneration
        }

        desiredEnabled = false
        let needsDriverCall = isAlwaysPreparedEnabled || driver.isRecordingAlwaysPreparedMode
        guard needsDriverCall else {
            preparedProcessingConfig = nil
            lastPreparedOptions = nil
            return .unchangedDisabled
        }

        do {
            try await driver.setRecordingAlwaysPreparedMode(false, audioProcessingOptions: nil)
            lastErrorDescription = nil
        } catch {
            let sanitized = Self.sanitizeErrorDescription(error)
            lastErrorDescription = sanitized
            emitWarning("mumbo.audio.alwaysPrepared action=disable_error reason=\(reason) error=\(sanitized)")
        }

        guard generation == activeGeneration else {
            return .skippedStaleGeneration
        }

        isAlwaysPreparedEnabled = driver.isRecordingAlwaysPreparedMode
        preparedProcessingConfig = nil
        lastPreparedOptions = nil
        disableCount += 1
        return .disabled
    }

    /// Convenience alias for exiting/superseded `connect()` paths so stale attempts
    /// never clobber a newer active or warm-switching room.
    @discardableResult
    public func disableIfOwned(
        generation: UInt64,
        reason: String
    ) async -> AudioEngineAlwaysPreparedAction {
        await disable(generation: generation, reason: reason)
    }

    /// Schedules a generation-guarded teardown from synchronous delegate callbacks
    /// (such as `handleRoomDidDisconnect`).
    public func scheduleDisable(generation: UInt64, reason: String) {
        guard generation == activeGeneration else { return }
        desiredEnabled = false
        scheduledDisableTask?.cancel()
        scheduledDisableTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.disable(generation: generation, reason: reason)
        }
    }

    public func recordSwitchDiagnostics(_ diagnostics: AudioEngineSwitchDiagnostics) {
        lastDiagnostics = diagnostics
        let summary = diagnostics.redactedSummary()
        #if canImport(OSLog)
        Self.logger.debug("\(summary, privacy: .public)")
        #endif
        onDiagnostics?(diagnostics)
    }

    public static func elapsedMilliseconds(since startNs: UInt64, nowNs: UInt64 = mumboMonotonicNowNs()) -> Double {
        guard nowNs >= startNs else { return 0 }
        return Double(nowNs - startNs) / 1_000_000.0
    }

    private func emitWarning(_ message: String) {
        #if canImport(OSLog)
        Self.logger.warning("\(message, privacy: .public)")
        #endif
        onWarning?(message)
    }

    /// Strips any potential URL/query credential substrings from SDK error text before logging.
    static func sanitizeErrorDescription(_ error: Error) -> String {
        if let lkError = error as? LiveKitError {
            return "LiveKitError(\(lkError.type.rawValue))"
        }
        let raw = (error as NSError)
        return "\(raw.domain)(\(raw.code))"
    }
}
