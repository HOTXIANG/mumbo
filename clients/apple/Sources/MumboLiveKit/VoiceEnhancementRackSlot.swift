import Foundation
import LiveKit
import MumboCore

/// Immutable snapshot published lock-free from control threads to the real-time audio capture thread
/// via `MumboLockFreeSnapshotSlot<MumboVoiceEnhancementSlotSnapshot>`.
public final class MumboVoiceEnhancementSlotSnapshot: @unchecked Sendable {
    public let configuredTier: VoiceEnhancementTier
    public let effectiveTier: VoiceEnhancementTier
    public let isBypassedForHiRes: Bool
    public let isHybridVPIOAECEnabled: Bool
    public let isTargetSpeechAGCEnabled: Bool
    public let isResidualEchoFallbackEnabled: Bool
    public let provider: (any NoiseCancellationProvider)?

    public init(
        configuredTier: VoiceEnhancementTier,
        effectiveTier: VoiceEnhancementTier,
        isBypassedForHiRes: Bool,
        isHybridVPIOAECEnabled: Bool,
        isTargetSpeechAGCEnabled: Bool,
        isResidualEchoFallbackEnabled: Bool = false,
        provider: (any NoiseCancellationProvider)?
    ) {
        self.configuredTier = configuredTier
        self.effectiveTier = effectiveTier
        self.isBypassedForHiRes = isBypassedForHiRes
        self.isHybridVPIOAECEnabled = isHybridVPIOAECEnabled
        self.isTargetSpeechAGCEnabled = isTargetSpeechAGCEnabled
        self.isResidualEchoFallbackEnabled = isResidualEchoFallbackEnabled
        self.provider = provider
    }
}

/// Real-time safe extension slot mounted inside `LiveKitAudioRackProcessor`'s capture chain.
///
/// Audio callback invariants:
/// - Zero locks (`NSLock`, `os_unfair_lock`, etc.) on the audio thread.
/// - Zero heap allocation and zero Objective-C messaging on the audio thread.
/// - Uses `MumboLockFreeSnapshotSlot` (hazard pointers from `MumboCore/LockFreeAudioDSP.swift`)
///   for safe lock-free tier / provider swaps.
/// - Monitors Real-Time Factor (`RTF = processDuration / frameBudget`); when `RTF > 0.5` persists
///   across consecutive hops, steps down atomically to `.standard` fallback and flags control-thread
///   notification (`pollRuntimeState()`).
/// - Automatically bypasses neural 3A, BVC, and Post-VAD `MumboTargetSpeechAGC` in Hi-Res / `music_hifi` mode.
public final class MumboVoiceEnhancementSlot: @unchecked Sendable {
    public static let defaultRTFThreshold: Float = 0.5
    public static let defaultOverBudgetHopsToDegrade: Int32 = 5
    private static let farEndScratchCapacityFrames = 4_096

    public let snapshotSlot: MumboLockFreeSnapshotSlot<MumboVoiceEnhancementSlotSnapshot>
    public let targetSpeechAGC: MumboTargetSpeechAGC
    public let residualEchoSuppressor: MumboResidualEchoSuppressor
    public let farEndReferenceRingBuffer: MumboLockFreeMonitorRingBuffer?

    private let rtfThresholdBits: UnsafeMutablePointer<Int32>
    private let overBudgetLimitAtomic: UnsafeMutablePointer<Int32>
    private let consecutiveOverBudgetAtomic: UnsafeMutablePointer<Int32>
    private let degradedFlag: UnsafeMutablePointer<Int32>
    private let pendingNotificationFlag: UnsafeMutablePointer<Int32>
    private let lastRTFBits: UnsafeMutablePointer<Int32>
    private let simulatedDurationNsAtomic: UnsafeMutablePointer<Int32>
    private let farEndTapEnabledFlag: UnsafeMutablePointer<Int32>
    private let farEndScratchLeft: UnsafeMutablePointer<Float>
    private let farEndScratchRight: UnsafeMutablePointer<Float>
    private let farEndScratchMono: UnsafeMutablePointer<Float>
    private let farEndScratchPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    // Control-thread synchronization only (never touched on the real-time audio thread).
    private let controlLock = NSLock()
    private var _onRuntimeStateChange: (@Sendable (VoiceEnhancementRuntimeState) -> Void)?
    private var _lastConfiguredTier: VoiceEnhancementTier = .standard
    private var _lastResolvedState: VoiceEnhancementRuntimeState = .idle

    public init(
        initialSnapshot: MumboVoiceEnhancementSlotSnapshot? = nil,
        targetSpeechAGC: MumboTargetSpeechAGC = MumboTargetSpeechAGC(),
        residualEchoSuppressor: MumboResidualEchoSuppressor = MumboResidualEchoSuppressor(),
        farEndReferenceRingBuffer: MumboLockFreeMonitorRingBuffer? = nil,
        rtfThreshold: Float = defaultRTFThreshold,
        overBudgetHopsToDegrade: Int32 = defaultOverBudgetHopsToDegrade
    ) {
        self.snapshotSlot = MumboLockFreeSnapshotSlot(initial: initialSnapshot)
        self.targetSpeechAGC = targetSpeechAGC
        self.residualEchoSuppressor = residualEchoSuppressor
        self.farEndReferenceRingBuffer = farEndReferenceRingBuffer

        rtfThresholdBits = .allocate(capacity: 1)
        let clampedThreshold = rtfThreshold.isFinite ? max(0.1, min(1.0, rtfThreshold)) : Self.defaultRTFThreshold
        rtfThresholdBits.initialize(to: Int32(bitPattern: clampedThreshold.bitPattern))

        overBudgetLimitAtomic = .allocate(capacity: 1)
        overBudgetLimitAtomic.initialize(to: max(1, overBudgetHopsToDegrade))

        consecutiveOverBudgetAtomic = .allocate(capacity: 1)
        consecutiveOverBudgetAtomic.initialize(to: 0)

        degradedFlag = .allocate(capacity: 1)
        degradedFlag.initialize(to: 0)

        pendingNotificationFlag = .allocate(capacity: 1)
        pendingNotificationFlag.initialize(to: 0)

        lastRTFBits = .allocate(capacity: 1)
        lastRTFBits.initialize(to: 0)

        simulatedDurationNsAtomic = .allocate(capacity: 1)
        simulatedDurationNsAtomic.initialize(to: 0)

        farEndTapEnabledFlag = .allocate(capacity: 1)
        farEndTapEnabledFlag.initialize(to: (initialSnapshot?.isResidualEchoFallbackEnabled == true) ? 1 : 0)

        farEndScratchLeft = .allocate(capacity: Self.farEndScratchCapacityFrames)
        farEndScratchLeft.initialize(repeating: 0.0, count: Self.farEndScratchCapacityFrames)
        farEndScratchRight = .allocate(capacity: Self.farEndScratchCapacityFrames)
        farEndScratchRight.initialize(repeating: 0.0, count: Self.farEndScratchCapacityFrames)
        farEndScratchMono = .allocate(capacity: Self.farEndScratchCapacityFrames)
        farEndScratchMono.initialize(repeating: 0.0, count: Self.farEndScratchCapacityFrames)
        farEndScratchPtrs = .allocate(capacity: 2)
        farEndScratchPtrs.advanced(by: 0).initialize(to: farEndScratchLeft)
        farEndScratchPtrs.advanced(by: 1).initialize(to: farEndScratchRight)
    }

    deinit {
        rtfThresholdBits.deinitialize(count: 1); rtfThresholdBits.deallocate()
        overBudgetLimitAtomic.deinitialize(count: 1); overBudgetLimitAtomic.deallocate()
        consecutiveOverBudgetAtomic.deinitialize(count: 1); consecutiveOverBudgetAtomic.deallocate()
        degradedFlag.deinitialize(count: 1); degradedFlag.deallocate()
        pendingNotificationFlag.deinitialize(count: 1); pendingNotificationFlag.deallocate()
        lastRTFBits.deinitialize(count: 1); lastRTFBits.deallocate()
        simulatedDurationNsAtomic.deinitialize(count: 1); simulatedDurationNsAtomic.deallocate()
        farEndTapEnabledFlag.deinitialize(count: 1); farEndTapEnabledFlag.deallocate()
        farEndScratchPtrs.deinitialize(count: 2); farEndScratchPtrs.deallocate()
        farEndScratchMono.deinitialize(count: Self.farEndScratchCapacityFrames); farEndScratchMono.deallocate()
        farEndScratchRight.deinitialize(count: Self.farEndScratchCapacityFrames); farEndScratchRight.deallocate()
        farEndScratchLeft.deinitialize(count: Self.farEndScratchCapacityFrames); farEndScratchLeft.deallocate()
    }

    /// Wait-free atomic check read by `masterBusProcessor` (`renderPreProcessingDelegate`)
    /// so far-end reference tapping is skipped completely when bypassed (Hi-Res / `music_hifi` / `.off`).
    @inline(__always)
    public var isFarEndReferenceTapEnabled: Bool {
        MumboLockFreeAtomics.loadBool(farEndTapEnabledFlag)
    }

    /// Requests a race-free reset of the residual echo suppressor state (callable from control threads).
    public func requestEchoSuppressorReset() {
        residualEchoSuppressor.requestReset()
    }

    /// Reads the latest lock-free AEC telemetry snapshot off the audio thread.
    /// Always reports `hardwareDeviceVerified == false` for unverified/synthetic/post-APM runs.
    public func aecTelemetrySnapshot() -> VoiceEnhancementAECTelemetry {
        residualEchoSuppressor.telemetrySnapshot()
    }

    /// Registers an off-audio-thread observer notified when `pollRuntimeState()` observes a transition
    /// (such as `RTF > 0.5` automatic step-down to `.standard` or Hi-Res auto-bypass).
    public func setRuntimeStateHandler(_ handler: (@Sendable (VoiceEnhancementRuntimeState) -> Void)?) {
        controlLock.lock()
        _onRuntimeStateChange = handler
        controlLock.unlock()
    }

    /// Control-thread API: publishes a new immutable voice enhancement configuration lock-free.
    @discardableResult
    public func updateConfiguration(
        configuredTier: VoiceEnhancementTier,
        profile: ChannelAudioProfile,
        hiResAudioEnabled: Bool,
        voiceProcessingEnabled: Bool = true,
        postVADAGCEnabled: Bool = true,
        provider: (any NoiseCancellationProvider)? = nil,
        hasRequiredModels: Bool = true,
        hasLocalVoiceprint: Bool = true
    ) -> VoiceEnhancementRuntimeState {
        let resolved = VoiceEnhancementPolicy.resolveRuntimeState(
            configuredTier: configuredTier,
            profile: profile,
            hiResAudioEnabled: hiResAudioEnabled,
            voiceProcessingEnabled: voiceProcessingEnabled,
            hasRequiredModels: hasRequiredModels,
            hasLocalVoiceprint: hasLocalVoiceprint,
            rtfEstimate: Double(MumboLockFreeAtomics.loadFloat(lastRTFBits))
        )

        let safeProvider: (any NoiseCancellationProvider)? = {
            guard !resolved.isBypassedForHiRes,
                  resolved.activeTier.requiresDownloadedModels,
                  let provider,
                  !provider.isCloudOnly,
                  provider.isAvailable else {
                return nil
            }
            return provider
        }()

        let residualFallbackEnabled = !resolved.isBypassedForHiRes
            && voiceProcessingEnabled
            && resolved.activeTier != .off
        let snapshot = MumboVoiceEnhancementSlotSnapshot(
            configuredTier: configuredTier,
            effectiveTier: resolved.activeTier,
            isBypassedForHiRes: resolved.isBypassedForHiRes,
            isHybridVPIOAECEnabled: !resolved.isBypassedForHiRes && voiceProcessingEnabled && resolved.activeTier.usesLinearAEC,
            isTargetSpeechAGCEnabled: !resolved.isBypassedForHiRes && postVADAGCEnabled && resolved.activeTier != .off,
            isResidualEchoFallbackEnabled: residualFallbackEnabled,
            provider: safeProvider
        )

        // Reset degraded latch when switching tiers or entering Hi-Res bypass.
        MumboLockFreeAtomics.storeBool(false, to: degradedFlag)
        MumboLockFreeAtomics.storeInt32(0, to: consecutiveOverBudgetAtomic)
        MumboLockFreeAtomics.storeBool(residualFallbackEnabled, to: farEndTapEnabledFlag)
        if !residualFallbackEnabled {
            residualEchoSuppressor.requestReset()
        }
        targetSpeechAGC.setBypassed(snapshot.isBypassedForHiRes)
        targetSpeechAGC.setEnabled(snapshot.isTargetSpeechAGCEnabled)
        snapshotSlot.publish(snapshot)

        controlLock.lock()
        _lastConfiguredTier = configuredTier
        _lastResolvedState = resolved
        let handler = _onRuntimeStateChange
        controlLock.unlock()

        handler?(resolved)
        return resolved
    }

    /// Control-thread API: clears an `RTF > 0.5` degradation latch so the configured neural tier can be retried.
    public func retryFromDegradedState() {
        MumboLockFreeAtomics.storeBool(false, to: degradedFlag)
        MumboLockFreeAtomics.storeInt32(0, to: consecutiveOverBudgetAtomic)
        MumboLockFreeAtomics.storeFloat(0.0, to: lastRTFBits)
        MumboLockFreeAtomics.storeBool(true, to: pendingNotificationFlag)
        _ = pollRuntimeState()
    }

    /// Testing helper: injects a deterministic processing duration (nanoseconds) for offline RTF watchdog tests.
    /// Pass `0` to measure real monotonic elapsed time via `mumboMonotonicNowNs()`.
    public func setSimulatedProcessDurationNs(_ durationNs: Int32) {
        MumboLockFreeAtomics.storeInt32(max(0, durationNs), to: simulatedDurationNsAtomic)
    }

    /// Control-thread API: reads the current runtime state atomically and dispatches `onRuntimeStateChange`
    /// if the real-time thread flagged a degradation transition.
    @discardableResult
    public func pollRuntimeState() -> VoiceEnhancementRuntimeState {
        let state = currentRuntimeState()
        if MumboLockFreeAtomics.compareAndSwapInt32(old: 1, new: 0, at: pendingNotificationFlag) {
            controlLock.lock()
            let handler = _onRuntimeStateChange
            controlLock.unlock()
            handler?(state)
        }
        return state
    }

    /// Returns the latest non-blocking runtime state snapshot.
    public func currentRuntimeState() -> VoiceEnhancementRuntimeState {
        let rtf = Double(MumboLockFreeAtomics.loadFloat(lastRTFBits))
        let isDegraded = MumboLockFreeAtomics.loadBool(degradedFlag)
        let telemetry = residualEchoSuppressor.telemetrySnapshot()

        controlLock.lock()
        let base = _lastResolvedState
        let configured = _lastConfiguredTier
        controlLock.unlock()

        if base.isBypassedForHiRes {
            return VoiceEnhancementRuntimeState(
                configuredTier: base.configuredTier,
                activeTier: base.activeTier,
                fallbackReason: base.fallbackReason,
                rtfEstimate: base.rtfEstimate,
                isBypassedForHiRes: true,
                activeFallbackTier: base.activeFallbackTier,
                statusMessage: base.statusMessage,
                aecTelemetry: VoiceEnhancementAECTelemetry(
                    erleDB: 0.0,
                    doubleTalkClipRatio: 0.0,
                    howlingDetected: false,
                    residualFallbackActive: false,
                    farEndReferenceActive: false,
                    hardwareDeviceVerified: false
                )
            )
        }

        if isDegraded {
            return VoiceEnhancementRuntimeState(
                configuredTier: configured,
                activeTier: .standard,
                fallbackReason: .rtfBudgetExceeded,
                rtfEstimate: rtf,
                isBypassedForHiRes: false,
                activeFallbackTier: .standard,
                statusMessage: String(
                    format: "Neural processing exceeded real-time budget (RTF %.2f > 0.50). Switched to Standard fallback.",
                    rtf
                ),
                aecTelemetry: telemetry
            )
        }

        let resolvedReason: VoiceEnhancementFallbackReason = (base.fallbackReason == .none && telemetry.residualFallbackActive)
            ? .residualEchoFallback
            : base.fallbackReason

        return VoiceEnhancementRuntimeState(
            configuredTier: base.configuredTier,
            activeTier: base.activeTier,
            fallbackReason: resolvedReason,
            rtfEstimate: rtf,
            isBypassedForHiRes: base.isBypassedForHiRes,
            activeFallbackTier: base.activeFallbackTier,
            statusMessage: base.statusMessage,
            aecTelemetry: telemetry
        )
    }

    /// Real-time audio callback entrypoint.
    /// Strictly zero-lock, zero-allocation, zero-ObjC.
    public func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleRateHz: Int,
        targetSpeechProbability: Float,
        sampleScale: Float = MumboAudioDSPHelpers.int16ToUnit,
        farEndReference: UnsafePointer<Float>? = nil,
        farEndFrameCount: Int = 0,
        farEndSampleScale: Float = 1.0
    ) {
        guard channelCount > 0, frameCount > 0 else { return }

        snapshotSlot.withCurrentSnapshot { snapshot in
            guard let snapshot else { return }
            if snapshot.isBypassedForHiRes || snapshot.effectiveTier == .off {
                return
            }

            let isDegraded = MumboLockFreeAtomics.loadBool(degradedFlag)

            // Run residual software echo fallback when active and not bypassed for Hi-Res / .off.
            if snapshot.isResidualEchoFallbackEnabled {
                if let farEndReference, farEndFrameCount > 0 {
                    residualEchoSuppressor.processInPlace(
                        channels: channels,
                        channelCount: channelCount,
                        frameCount: frameCount,
                        farEndMono: farEndReference,
                        farEndFrameCount: farEndFrameCount,
                        sampleScale: sampleScale,
                        farEndSampleScale: farEndSampleScale
                    )
                } else if let ring = farEndReferenceRingBuffer {
                    let readFrames = min(frameCount, Self.farEndScratchCapacityFrames)
                    let popped = ring.read(
                        into: farEndScratchPtrs,
                        channelCount: 2,
                        frameCount: readFrames,
                        gain: 1.0,
                        muted: false
                    )
                    if popped > 0 {
                        for i in 0..<popped {
                            farEndScratchMono[i] = 0.5 * (farEndScratchLeft[i] + farEndScratchRight[i])
                        }
                        residualEchoSuppressor.processInPlace(
                            channels: channels,
                            channelCount: channelCount,
                            frameCount: readFrames,
                            farEndMono: farEndScratchMono,
                            farEndFrameCount: popped,
                            sampleScale: sampleScale,
                            farEndSampleScale: 1.0
                        )
                    } else {
                        residualEchoSuppressor.processInPlace(
                            channels: channels,
                            channelCount: channelCount,
                            frameCount: frameCount,
                            farEndMono: nil,
                            farEndFrameCount: 0,
                            sampleScale: sampleScale,
                            farEndSampleScale: 1.0
                        )
                    }
                }
            }

            // Run neural provider when active and not degraded by RTF watchdog.
            if !isDegraded, let provider = snapshot.provider {
                let simulatedNs = MumboLockFreeAtomics.loadInt32(simulatedDurationNsAtomic)
                let startNs: UInt64 = simulatedNs > 0 ? 0 : mumboMonotonicNowNs()

                provider.processInPlace(
                    channels: channels,
                    channelCount: channelCount,
                    frameCount: frameCount
                )

                let elapsedNs: UInt64
                if simulatedNs > 0 {
                    elapsedNs = UInt64(simulatedNs)
                } else {
                    let endNs = mumboMonotonicNowNs()
                    elapsedNs = endNs >= startNs ? (endNs - startNs) : 0
                }

                let safeRate = Double(max(8_000, sampleRateHz))
                let frameBudgetNs = (Double(frameCount) / safeRate) * 1_000_000_000.0
                if frameBudgetNs > 0.0 {
                    let instantRTF = Float(Double(elapsedNs) / frameBudgetNs)
                    let prevRTF = MumboLockFreeAtomics.loadFloat(lastRTFBits)
                    let ewmaRTF = prevRTF == 0.0 ? instantRTF : (0.75 * prevRTF + 0.25 * instantRTF)
                    MumboLockFreeAtomics.storeFloat(ewmaRTF, to: lastRTFBits)

                    let threshold = MumboLockFreeAtomics.loadFloat(rtfThresholdBits)
                    if instantRTF > threshold {
                        let count = MumboLockFreeAtomics.incrementInt32(consecutiveOverBudgetAtomic)
                        let limit = MumboLockFreeAtomics.loadInt32(overBudgetLimitAtomic)
                        if count >= limit {
                            MumboLockFreeAtomics.storeBool(true, to: degradedFlag)
                            MumboLockFreeAtomics.storeBool(true, to: pendingNotificationFlag)
                        }
                    } else {
                        MumboLockFreeAtomics.storeInt32(0, to: consecutiveOverBudgetAtomic)
                    }
                }
            }

            // Apply deterministic Post-VAD LUFS/RMS AGC driven by target speech probability.
            if snapshot.isTargetSpeechAGCEnabled {
                targetSpeechAGC.processNonInterleavedInPlace(
                    channels: channels,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    sampleRateHz: sampleRateHz,
                    targetSpeechProbability: targetSpeechProbability,
                    sampleScale: sampleScale
                )
            }
        }
    }

    /// Maps an `AudioProcessingConfig` into LiveKit hybrid Apple `VoiceProcessingIO` capture options,
    /// guaranteeing WebRTC pre-VAD capture AGC remains unconditionally disabled (`false`).
    public static func hybridVPIOCaptureOptions(from config: AudioProcessingConfig) -> AudioCaptureOptions {
        LiveKitAudioProfileMapper.makeHybridVPIOCaptureOptions(from: config)
    }
}
