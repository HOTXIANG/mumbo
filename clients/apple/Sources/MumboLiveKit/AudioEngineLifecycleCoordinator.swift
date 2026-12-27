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
    var isPlatformVoiceProcessingAllowed: Bool { get }
    func setRecordingAlwaysPreparedMode(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws
    func setPlatformVoiceProcessingAllowed(_ allowed: Bool) async throws
    func readAudioProcessingBackendStatus() -> AudioProcessingBackendStatus?
}

/// Live driver backed by `LiveKit.AudioManager.shared`.
///
/// Obeys Mumbo's Strict Audio Lifecycle Rule: never accesses `AudioManager.shared`
/// during initialization; only reads/mutates it when an active call requests it.
/// Dispatches blocking ADM calls off `@MainActor` so UI and signaling startup never stall.
@MainActor
public final class LiveKitAudioEngineAlwaysPreparedDriver: AudioEngineAlwaysPreparedDriver {
    public init() {}

    public var isRecordingAlwaysPreparedMode: Bool {
        AudioManager.shared.isRecordingAlwaysPreparedMode
    }

    public var isPlatformVoiceProcessingAllowed: Bool {
        AudioManager.shared.isPlatformVoiceProcessingAllowed
    }

    public func setRecordingAlwaysPreparedMode(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws {
        try await Self.performSetRecordingAlwaysPreparedModeOffMainActor(
            enabled,
            audioProcessingOptions: audioProcessingOptions
        )
    }

    public func setPlatformVoiceProcessingAllowed(_ allowed: Bool) async throws {
        try await Self.performSetPlatformVoiceProcessingAllowedOffMainActor(allowed)
    }

    public func readAudioProcessingBackendStatus() -> AudioProcessingBackendStatus? {
        let manager = AudioManager.shared
        let processing = manager.audioProcessingState
        let platform = manager.platformVoiceProcessingState
        return AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: manager.isPlatformVoiceProcessingAllowed,
            echoCancellation: Self.mapImplementation(processing.echoCancellation.effective),
            noiseSuppression: Self.mapImplementation(processing.noiseSuppression.effective),
            autoGainControl: Self.mapImplementation(processing.autoGainControl.effective),
            highpassFilter: Self.mapImplementation(processing.highpassFilter.effective),
            isPlatformVPIOActive: platform.voiceProcessingEnabled.isActive,
            isPlatformVPIOBypassed: platform.voiceProcessingBypassed.isActive
        )
    }

    private static func mapImplementation(
        _ implementation: AudioProcessingImplementation
    ) -> AudioProcessingBackendImplementation {
        switch implementation {
        case .unknown: .unknown
        case .disabled: .disabled
        case .software: .software
        case .platform: .platform
        case .softwareAndPlatform: .softwareAndPlatform
        }
    }

    private nonisolated static func performSetRecordingAlwaysPreparedModeOffMainActor(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await AudioManager.shared.setRecordingAlwaysPreparedMode(
                enabled,
                audioProcessingOptions: audioProcessingOptions
            )
        }.value
    }

    private nonisolated static func performSetPlatformVoiceProcessingAllowedOffMainActor(
        _ allowed: Bool
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try AudioManager.shared.setPlatformVoiceProcessingAllowed(allowed)
        }.value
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
    public let serverConnectMs: Double
    public let tokenMintMs: Double
    public let micPermissionMs: Double
    public let audioPrepareMs: Double
    public let roomConnectMs: Double
    public let audioSubscribeMs: Double
    public let micPublishMs: Double
    public let timeToEnterMs: Double
    public let totalReadyMs: Double
    public let serverTiming: MumboTokenServerTiming?
    public let reusedCaptureOptions: Bool
    public let skippedRackAttach: Bool
    public let skippedNCAttach: Bool

    /// Backward-compatible aliases.
    public var prepareMs: Double { audioPrepareMs }
    public var connectMs: Double { roomConnectMs }
    public var totalMs: Double { totalReadyMs }

    public init(
        mode: AudioEngineSwitchMode,
        alwaysPreparedAction: AudioEngineAlwaysPreparedAction,
        serverConnectMs: Double = 0,
        tokenMintMs: Double = 0,
        micPermissionMs: Double = 0,
        prepareMs: Double,
        connectMs: Double,
        audioSubscribeMs: Double = 0,
        micPublishMs: Double,
        timeToEnterMs: Double = 0,
        totalMs: Double,
        serverTiming: MumboTokenServerTiming? = nil,
        reusedCaptureOptions: Bool,
        skippedRackAttach: Bool,
        skippedNCAttach: Bool
    ) {
        self.mode = mode
        self.alwaysPreparedAction = alwaysPreparedAction
        self.serverConnectMs = Self.sanitizeNonNegative(serverConnectMs)
        self.tokenMintMs = Self.sanitizeNonNegative(tokenMintMs)
        self.micPermissionMs = Self.sanitizeNonNegative(micPermissionMs)
        self.audioPrepareMs = Self.sanitizeNonNegative(prepareMs)
        self.roomConnectMs = Self.sanitizeNonNegative(connectMs)
        self.audioSubscribeMs = Self.sanitizeNonNegative(audioSubscribeMs)
        self.micPublishMs = Self.sanitizeNonNegative(micPublishMs)
        self.timeToEnterMs = Self.sanitizeNonNegative(timeToEnterMs)
        self.totalReadyMs = Self.sanitizeNonNegative(totalMs)
        self.serverTiming = serverTiming
        self.reusedCaptureOptions = reusedCaptureOptions
        self.skippedRackAttach = skippedRackAttach
        self.skippedNCAttach = skippedNCAttach
    }

    public func toJoinTimingSnapshot() -> MumboJoinTimingSnapshot {
        MumboJoinTimingSnapshot(
            mode: mode.rawValue,
            alwaysPreparedAction: alwaysPreparedAction.rawValue,
            serverConnectMs: serverConnectMs,
            tokenMintMs: tokenMintMs,
            micPermissionMs: micPermissionMs,
            audioPrepareMs: audioPrepareMs,
            roomConnectMs: roomConnectMs,
            audioSubscribeMs: audioSubscribeMs,
            micPublishMs: micPublishMs,
            timeToEnterMs: timeToEnterMs,
            totalReadyMs: totalReadyMs,
            serverTimingACLMs: serverTiming?.aclMs,
            serverTimingConflictMs: serverTiming?.conflictMs,
            serverTimingMintMs: serverTiming?.mintMs,
            reusedCaptureOptions: reusedCaptureOptions,
            skippedRackAttach: skippedRackAttach,
            skippedNCAttach: skippedNCAttach
        )
    }

    public func redactedSummary() -> String {
        toJoinTimingSnapshot().redactedSummary()
    }

    private static func sanitizeNonNegative(_ value: Double) -> Double {
        value.isFinite && value >= 0.0 ? value : 0.0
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
    public private(set) var lastPlatformVoiceProcessingAllowed: Bool?
    public private(set) var platformPolicyUpdateCount: Int = 0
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
    private var intentSequence: UInt64 = 0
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
        let targetAllowPlatformVPIO = !config.preferNonDuckingVoiceMode
        let policyChanged = (lastPlatformVoiceProcessingAllowed != targetAllowPlatformVPIO)
        let wasAlreadyPrepared = isAlwaysPreparedEnabled
        let driverCurrentlyPrepared = driver.isRecordingAlwaysPreparedMode
        desiredEnabled = true
        intentSequence &+= 1
        let capturedIntent = intentSequence

        if !policyChanged && wasAlreadyPrepared && driverCurrentlyPrepared && lastPreparedOptions == targetOptions {
            preparedProcessingConfig = config
            return .reused
        }

        if policyChanged {
            let appliedPolicy = await applyPlatformVoiceProcessingPolicy(
                generation: generation,
                allowPlatformVoiceProcessing: targetAllowPlatformVPIO
            )
            guard generation == activeGeneration else {
                return .skippedStaleGeneration
            }
            if !appliedPolicy {
                emitWarning("mumbo.audio.platformVPIO action=continue_after_policy_error allowed=\(targetAllowPlatformVPIO)")
            }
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

        // Privacy safety belt: if a newer disconnect/idle generation OR a same-generation
        // disable() rollback ran while enabling was in flight and expects alwaysPrepared == false,
        // immediately roll back the dangling enable so the OS mic indicator never leaks.
        guard generation == activeGeneration, desiredEnabled, intentSequence == capturedIntent else {
            if !desiredEnabled && driver.isRecordingAlwaysPreparedMode {
                try? await driver.setRecordingAlwaysPreparedMode(false, audioProcessingOptions: nil)
            }
            return generation == activeGeneration ? .disabled : .skippedStaleGeneration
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
        intentSequence &+= 1
        let needsDriverCall = isAlwaysPreparedEnabled || driver.isRecordingAlwaysPreparedMode
        guard needsDriverCall else {
            preparedProcessingConfig = nil
            lastPreparedOptions = nil
            lastPlatformVoiceProcessingAllowed = nil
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
        lastPlatformVoiceProcessingAllowed = nil
        disableCount += 1
        return .disabled
    }

    /// Updates LiveKit's app-level platform VPIO policy strictly while an active generation owns the session.
    /// Skips redundant driver calls when the policy is unchanged.
    @discardableResult
    public func applyPlatformVoiceProcessingPolicy(
        generation: UInt64,
        allowPlatformVoiceProcessing: Bool
    ) async -> Bool {
        guard generation == activeGeneration else {
            return false
        }
        if lastPlatformVoiceProcessingAllowed == allowPlatformVoiceProcessing {
            return true
        }
        do {
            try await driver.setPlatformVoiceProcessingAllowed(allowPlatformVoiceProcessing)
            guard generation == activeGeneration else {
                return false
            }
            lastPlatformVoiceProcessingAllowed = allowPlatformVoiceProcessing
            platformPolicyUpdateCount += 1
            return true
        } catch {
            let sanitized = Self.sanitizeErrorDescription(error)
            lastErrorDescription = sanitized
            emitWarning(
                "mumbo.audio.platformVPIO action=policy_error allowed=\(allowPlatformVoiceProcessing) error=\(sanitized)"
            )
            return false
        }
    }

    /// Reads back the live resolved audio processing backend state from the driver.
    /// Callers MUST invoke this only while connected to an active voice session.
    public func readAudioProcessingBackendStatus() -> AudioProcessingBackendStatus? {
        driver.readAudioProcessingBackendStatus()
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
        intentSequence &+= 1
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
