import Darwin
import Foundation

// MARK: - Custom Audio I/O & Hardware AEC/ERLE Gate (ADR 0005 / Issue #319)

/// Gate policy controlling whether the experimental per-remote custom renderer (Option A)
/// may be enabled by default.
///
/// Per owner decisions `#28-D1=B`, `#29-D1=B`, and ADR 0005, Option B (stock LiveKit ADM
/// mixer + `input -> masterBus1/2` pre-fader ducking) remains the production default until
/// a real physical-device loudspeaker AEC/ERLE report passes all thresholds below.
public enum MumboCustomAudioIOGate {
    /// Hard safety default: custom renderer MUST stay off until physical ERLE verification passes.
    public static let defaultCustomRendererEnabled = false
    /// Minimum acceptable loudspeaker Echo Return Loss Enhancement (dB) on physical hardware.
    public static let requiredMinimumERLEdB: Double = 15.0
    /// Maximum acceptable P99 audio callback time as a percentage of the 10 ms (10,000 µs) budget.
    public static let maxAllowedP99BudgetPercent: Double = 25.0
    /// Maximum acceptable double-talk clipping ratio (`0.0...1.0`).
    public static let maxAllowedDoubleTalkClipRatio: Double = 0.01
    /// Real-time 48 kHz / 480-frame callback budget in microseconds.
    public static let standardBlockBudgetUs: Double = 10_000.0

    public static func evaluate(report: MumboAECERLEReport) -> MumboCustomAudioIOGateVerdict {
        var reasons: [String] = []
        if !report.hardwareDeviceVerified {
            reasons.append("Physical macOS/iOS loudspeaker acoustic rig verification is pending (synthetic offline run cannot unlock gate).")
        }
        if !report.erleDB.isFinite || report.erleDB < requiredMinimumERLEdB {
            reasons.append(String(format: "ERLE %.2f dB is below required %.2f dB.", report.erleDB, requiredMinimumERLEdB))
        }
        if report.howlingDetected {
            reasons.append("Acoustic feedback/howling detected.")
        }
        if !report.p99BudgetPercent.isFinite || report.p99BudgetPercent > maxAllowedP99BudgetPercent {
            reasons.append(String(format: "P99 callback budget %.2f%% exceeds %.2f%%.", report.p99BudgetPercent, maxAllowedP99BudgetPercent))
        }
        if !report.doubleTalkClipRatio.isFinite || report.doubleTalkClipRatio > maxAllowedDoubleTalkClipRatio {
            reasons.append(String(format: "Double-talk clipping ratio %.4f exceeds %.4f.", report.doubleTalkClipRatio, maxAllowedDoubleTalkClipRatio))
        }
        return MumboCustomAudioIOGateVerdict(
            passed: reasons.isEmpty,
            allowDefaultCustomRenderer: reasons.isEmpty,
            failureReasons: reasons
        )
    }
}

public struct MumboCustomAudioIOGateVerdict: Equatable, Sendable {
    public let passed: Bool
    public let allowDefaultCustomRenderer: Bool
    public let failureReasons: [String]

    public init(passed: Bool, allowDefaultCustomRenderer: Bool, failureReasons: [String]) {
        self.passed = passed
        self.allowDefaultCustomRenderer = allowDefaultCustomRenderer
        self.failureReasons = failureReasons
    }
}

// MARK: - AEC/ERLE & Callback Latency Verification Harness

public struct MumboLatencySummary: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let minUs: Double
    public let meanUs: Double
    public let p50Us: Double
    public let p95Us: Double
    public let p99Us: Double
    public let maxUs: Double

    public init(
        sampleCount: Int,
        minUs: Double,
        meanUs: Double,
        p50Us: Double,
        p95Us: Double,
        p99Us: Double,
        maxUs: Double
    ) {
        self.sampleCount = sampleCount
        self.minUs = minUs
        self.meanUs = meanUs
        self.p50Us = p50Us
        self.p95Us = p95Us
        self.p99Us = p99Us
        self.maxUs = maxUs
    }

    public static func compute(nanoseconds: inout [UInt64]) -> MumboLatencySummary {
        guard !nanoseconds.isEmpty else {
            return MumboLatencySummary(sampleCount: 0, minUs: 0, meanUs: 0, p50Us: 0, p95Us: 0, p99Us: 0, maxUs: 0)
        }
        nanoseconds.sort()
        let count = nanoseconds.count
        var total: Double = 0.0
        for value in nanoseconds {
            total += Double(value)
        }
        func percentile(_ p: Double) -> Double {
            let index = min(count - 1, max(0, Int(Double(count - 1) * p)))
            return Double(nanoseconds[index]) / 1_000.0
        }
        return MumboLatencySummary(
            sampleCount: count,
            minUs: Double(nanoseconds[0]) / 1_000.0,
            meanUs: (total / Double(count)) / 1_000.0,
            p50Us: percentile(0.50),
            p95Us: percentile(0.95),
            p99Us: percentile(0.99),
            maxUs: Double(nanoseconds[count - 1]) / 1_000.0
        )
    }

    public func p99BudgetPercent(budgetUs: Double = MumboCustomAudioIOGate.standardBlockBudgetUs) -> Double {
        guard budgetUs.isFinite, budgetUs > 0 else { return 0.0 }
        return (p99Us / budgetUs) * 100.0
    }
}

public struct MumboAECERLEReport: Codable, Equatable, Sendable {
    public let label: String
    public let hardwareDeviceVerified: Bool
    public let erleDB: Double
    public let doubleTalkClipRatio: Double
    public let howlingDetected: Bool
    public let latency: MumboLatencySummary
    public let blockBudgetUs: Double

    public var p99BudgetPercent: Double {
        latency.p99BudgetPercent(budgetUs: blockBudgetUs)
    }

    public init(
        label: String,
        hardwareDeviceVerified: Bool,
        erleDB: Double,
        doubleTalkClipRatio: Double,
        howlingDetected: Bool,
        latency: MumboLatencySummary,
        blockBudgetUs: Double = MumboCustomAudioIOGate.standardBlockBudgetUs
    ) {
        self.label = label
        self.hardwareDeviceVerified = hardwareDeviceVerified
        self.erleDB = erleDB
        self.doubleTalkClipRatio = doubleTalkClipRatio
        self.howlingDetected = howlingDetected
        self.latency = latency
        self.blockBudgetUs = blockBudgetUs
    }
}

/// Pure, zero-dependency acoustic metric & callback latency harness shared between
/// offline CI verification tests and the physical-device loudspeaker test procedure.
public enum MumboAECERLEHarness {
    /// Computes Echo Return Loss Enhancement in dB: `10 * log10(P_echo / P_residual)`.
    /// Positive values indicate echo attenuation; `<= 0` indicates no cancellation or amplification.
    public static func computeERLEdB(echoSignal: [Float], residualSignal: [Float]) -> Double {
        let count = min(echoSignal.count, residualSignal.count)
        guard count > 0 else { return 0.0 }
        var echoEnergy: Double = 0.0
        var residualEnergy: Double = 0.0
        for i in 0..<count {
            let e = echoSignal[i].isFinite ? Double(echoSignal[i]) : 0.0
            let r = residualSignal[i].isFinite ? Double(residualSignal[i]) : 0.0
            echoEnergy += e * e
            residualEnergy += r * r
        }
        guard echoEnergy > 1e-12 else { return 0.0 }
        let safeResidual = max(residualEnergy, 1e-12)
        return 10.0 * log10(echoEnergy / safeResidual)
    }

    /// Computes fraction of samples reaching/exceeding `clipThreshold` during double-talk.
    public static func computeClippingRatio(samples: [Float], clipThreshold: Float = 0.99) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        let threshold = clipThreshold.isFinite ? max(0.1, min(1.0, clipThreshold)) : 0.99
        var clipped = 0
        for sample in samples {
            if !sample.isFinite || abs(sample) >= threshold {
                clipped += 1
            }
        }
        return Double(clipped) / Double(samples.count)
    }

    /// Detects acoustic feedback/howling when trailing block RMS grows monotonically above threshold.
    public static func detectHowling(
        samples: [Float],
        blockSize: Int = 480,
        growthRatioThreshold: Double = 2.0,
        minimumTrailingRMS: Double = 0.08
    ) -> Bool {
        guard blockSize > 0, samples.count >= blockSize * 4 else { return false }
        let totalBlocks = samples.count / blockSize
        let firstRMS = blockRMS(samples: samples, start: 0, count: blockSize)
        let lastRMS = blockRMS(samples: samples, start: (totalBlocks - 1) * blockSize, count: blockSize)
        if lastRMS < minimumTrailingRMS {
            return false
        }
        if firstRMS <= 1e-6 {
            return lastRMS >= 0.25
        }
        return (lastRMS / firstRMS) >= growthRatioThreshold
    }

    /// Simulates a simple acoustic loudspeaker-to-mic FIR echo path so unit tests can
    /// validate ERLE calculation without physical hardware.
    public static func simulateEchoPath(farEnd: [Float], delaySamples: Int, attenuation: Float) -> [Float] {
        guard !farEnd.isEmpty else { return [] }
        let safeDelay = max(0, delaySamples)
        var echo = [Float](repeating: 0.0, count: farEnd.count)
        for i in safeDelay..<farEnd.count {
            let dry = farEnd[i - safeDelay]
            let secondary = (i - safeDelay >= 3) ? farEnd[i - safeDelay - 3] * 0.25 : 0.0
            echo[i] = (dry + secondary) * attenuation
        }
        return echo
    }

    private static func blockRMS(samples: [Float], start: Int, count: Int) -> Double {
        guard count > 0 else { return 0.0 }
        var sumSq: Double = 0.0
        for i in start..<(start + count) {
            let v = samples[i].isFinite ? Double(samples[i]) : 0.0
            sumSq += v * v
        }
        return (sumSq / Double(count)).squareRoot()
    }

    /// Builds a `MumboAECERLEReport` from live or synthetic `VoiceEnhancementAECTelemetry`.
    /// Always preserves `telemetry.hardwareDeviceVerified` so synthetic/post-APM runs can never
    /// unlock `MumboCustomAudioIOGate.allowDefaultCustomRenderer`.
    public static func makeReport(
        label: String,
        telemetry: VoiceEnhancementAECTelemetry,
        latency: MumboLatencySummary,
        blockBudgetUs: Double = MumboCustomAudioIOGate.standardBlockBudgetUs
    ) -> MumboAECERLEReport {
        MumboAECERLEReport(
            label: label,
            hardwareDeviceVerified: telemetry.hardwareDeviceVerified,
            erleDB: telemetry.erleDB,
            doubleTalkClipRatio: telemetry.doubleTalkClipRatio,
            howlingDetected: telemetry.howlingDetected,
            latency: latency,
            blockBudgetUs: blockBudgetUs
        )
    }
}

// MARK: - Real-Time-Safe Residual Software Echo Suppressor (Non-Ducking Mode)

/// Lock-free, zero-allocation, zero-ObjC streaming residual software echo suppressor
/// using coarse/fine lag estimation, a compact 32-tap time-aligned NLMS adaptive filter,
/// double-talk weight freeze, and a smooth soft-limiter ceiling.
///
/// Signal-placement invariant: when running inside LiveKit's `capturePostProcessingDelegate`,
/// the reference comes from `renderPreProcessingDelegate` and capture has already passed through
/// WebRTC APM. All telemetry published by this type therefore keeps `hardwareDeviceVerified = false`.
public final class MumboResidualEchoSuppressor: @unchecked Sendable {
    public static let defaultHistoryCapacity = 2_048 // Power of two (~42.7 ms @ 48 kHz)
    public static let defaultMaxSearchLag = 1_024    // (~21.3 ms @ 48 kHz)
    public static let defaultFilterLength = 32
    private static let preLagOffset = 4
    private static let howlingHistoryCapacity = 8
    private static let softLimitKnee: Float = 0.90
    private static let softLimitCeiling: Float = 0.985
    private static let farEndActiveRMSThreshold: Float = 0.004
    private static let residualEngageRatio: Float = 0.05
    private static let residualReleaseRatio: Float = 0.035
    private static let correlationEngageThreshold: Float = 0.25
    private static let correlationReleaseThreshold: Float = 0.18
    private static let nlmsStepSize: Float = 0.55
    private static let nlmsRegularization: Float = 1e-4

    private let historyCapacity: Int
    private let historyMask: Int
    private let maxSearchLag: Int
    private let filterLength: Int

    // Pre-allocated RT-thread-exclusive buffers (zero allocation after init).
    private let farEndHistory: UnsafeMutablePointer<Float>
    private let nlmsWeights: UnsafeMutablePointer<Float>
    private let blockRMSHistory: UnsafeMutablePointer<Float>
    private var historyWritePos: Int = 0
    private var historyValidCount: Int = 0
    private var lockedLag: Int = 0
    private var lockedCorr: Float = 0.0
    private var hasLockedLag: Bool = false
    private var fallbackActiveRT: Bool = false
    private var smoothedERLEdB: Float = 0.0
    private var hasERLESample: Bool = false
    private var howlingHistoryCount: Int = 0
    private var howlingHistoryHead: Int = 0
    private var lastResetEpochRT: UInt32 = 0

    // Control <-> RT lock-free atomics.
    private let resetEpoch = MumboAtomicU32(0)
    private let erleDBBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let clipRatioBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let howlingFlag = MumboAtomicU32(0)
    private let residualFallbackFlag = MumboAtomicU32(0)
    private let farEndActiveFlag = MumboAtomicU32(0)

    public init(
        historyCapacity: Int = defaultHistoryCapacity,
        maxSearchLag: Int = defaultMaxSearchLag,
        filterLength: Int = defaultFilterLength
    ) {
        var pow2 = 256
        let requestedCap = max(256, min(16_384, historyCapacity))
        while pow2 < requestedCap {
            pow2 <<= 1
        }
        let clampedFilter = max(8, min(64, filterLength))
        let clampedLag = max(16, min(pow2 - clampedFilter - 1, maxSearchLag))

        self.historyCapacity = pow2
        self.historyMask = pow2 - 1
        self.maxSearchLag = clampedLag
        self.filterLength = clampedFilter

        self.farEndHistory = .allocate(capacity: pow2)
        self.farEndHistory.initialize(repeating: 0.0, count: pow2)

        self.nlmsWeights = .allocate(capacity: clampedFilter)
        self.nlmsWeights.initialize(repeating: 0.0, count: clampedFilter)

        self.blockRMSHistory = .allocate(capacity: Self.howlingHistoryCapacity)
        self.blockRMSHistory.initialize(repeating: 0.0, count: Self.howlingHistoryCapacity)
    }

    deinit {
        farEndHistory.deinitialize(count: historyCapacity)
        farEndHistory.deallocate()
        nlmsWeights.deinitialize(count: filterLength)
        nlmsWeights.deallocate()
        blockRMSHistory.deinitialize(count: Self.howlingHistoryCapacity)
        blockRMSHistory.deallocate()
    }

    /// Race-free reset request callable from control threads (e.g., disconnect / warm switch).
    /// State is cleared lazily at the start of the next audio callback.
    public func requestReset() {
        let next = resetEpoch.loadRelaxed() &+ 1
        resetEpoch.storeRelease(next)
        erleDBBits.storeRelaxed(Float(0.0).bitPattern)
        clipRatioBits.storeRelaxed(Float(0.0).bitPattern)
        howlingFlag.storeRelaxed(0)
        residualFallbackFlag.storeRelaxed(0)
        farEndActiveFlag.storeRelaxed(0)
    }

    /// Reads the latest lock-free AEC telemetry snapshot off the audio thread.
    /// Always sets `hardwareDeviceVerified = false`.
    public func telemetrySnapshot() -> VoiceEnhancementAECTelemetry {
        let erle = Double(Float(bitPattern: erleDBBits.loadRelaxed()))
        let clip = Double(Float(bitPattern: clipRatioBits.loadRelaxed()))
        let howling = howlingFlag.loadRelaxed() != 0
        let residualActive = residualFallbackFlag.loadRelaxed() != 0
        let farEndActive = farEndActiveFlag.loadRelaxed() != 0
        return VoiceEnhancementAECTelemetry(
            erleDB: erle,
            doubleTalkClipRatio: clip,
            howlingDetected: howling,
            residualFallbackActive: residualActive,
            farEndReferenceActive: farEndActive,
            hardwareDeviceVerified: false,
            measurementContext: VoiceEnhancementAECTelemetry.syntheticOrPostAPMContext
        )
    }

    /// Real-time audio callback entrypoint.
    /// Strictly zero locks, zero heap allocations, zero Objective-C messaging.
    ///
    /// - Parameters:
    ///   - channels: Planar capture buffers mutated in place only when residual echo fallback engages.
    ///   - channelCount: Number of valid capture channels (`>= 1`).
    ///   - frameCount: Number of frames per channel in this callback.
    ///   - farEndMono: Optional normalized (`[-1, 1]` scaled by `farEndSampleScale`) far-end reference frames.
    ///   - farEndFrameCount: Number of valid frames in `farEndMono`.
    ///   - sampleScale: Multiplier converting `channels` into normalized unit `[-1, 1]` range.
    ///   - farEndSampleScale: Multiplier converting `farEndMono` into normalized unit `[-1, 1]` range.
    public func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        farEndMono: UnsafePointer<Float>?,
        farEndFrameCount: Int,
        sampleScale: Float = 1.0,
        farEndSampleScale: Float = 1.0
    ) {
        let epoch = resetEpoch.loadAcquire()
        if epoch != lastResetEpochRT {
            clearInternalStateRT()
            lastResetEpochRT = epoch
        }

        guard channelCount > 0, frameCount > 0 else { return }
        guard let farEndMono, farEndFrameCount > 0 else {
            farEndActiveFlag.storeRelaxed(0)
            residualFallbackFlag.storeRelaxed(0)
            fallbackActiveRT = false
            return
        }

        let safeScale = (sampleScale.isFinite && sampleScale > 0.0) ? sampleScale : 1.0
        let invScale = 1.0 / safeScale
        let safeFarScale = (farEndSampleScale.isFinite && farEndSampleScale > 0.0) ? farEndSampleScale : 1.0
        let validFarFrames = min(frameCount, farEndFrameCount)

        // 1. Append normalized far-end mono reference into the fixed circular delay history.
        let blockStartWrite = historyWritePos
        var farEnergy: Double = 0.0
        for i in 0..<validFarFrames {
            let s = MumboAudioDSPHelpers.sanitizeUnitSample(farEndMono[i] * safeFarScale)
            farEndHistory[(blockStartWrite + i) & historyMask] = s
            farEnergy += Double(s * s)
        }
        if validFarFrames < frameCount {
            for i in validFarFrames..<frameCount {
                farEndHistory[(blockStartWrite + i) & historyMask] = 0.0
            }
        }
        historyWritePos = (blockStartWrite + frameCount) & historyMask
        historyValidCount = min(historyCapacity, historyValidCount + frameCount)

        let farRMS = Float((farEnergy / Double(frameCount)).squareRoot())

        // 2. Measure pre-residual capture mono RMS (read-only pass; zero mutation if bypassed/idle).
        let primaryMic = channels[0]
        var preEnergy: Double = 0.0
        for i in 0..<frameCount {
            let m: Float
            if channelCount == 1 {
                m = MumboAudioDSPHelpers.sanitizeUnitSample(primaryMic[i] * safeScale)
            } else {
                var sum: Float = 0.0
                for ch in 0..<channelCount {
                    sum += MumboAudioDSPHelpers.sanitizeUnitSample(channels[ch][i] * safeScale)
                }
                m = sum / Float(channelCount)
            }
            preEnergy += Double(m * m)
        }
        let micPreRMS = Float((preEnergy / Double(frameCount)).squareRoot())

        guard farRMS >= Self.farEndActiveRMSThreshold else {
            farEndActiveFlag.storeRelaxed(0)
            residualFallbackFlag.storeRelaxed(0)
            fallbackActiveRT = false
            updateHowlingHistoryRT(blockRMS: micPreRMS)
            return
        }

        farEndActiveFlag.storeRelaxed(1)

        // 3. Coarse-to-fine delay estimation against circular far-end history (frozen during strong near-end speech).
        let maxAvailableLag = min(maxSearchLag, max(0, historyValidCount - filterLength - 1))
        let allowLagSearch = !hasLockedLag || micPreRMS <= farRMS * 1.8
        if allowLagSearch {
            let search = estimateLag(
                channelCount: channelCount,
                channels: channels,
                frameCount: frameCount,
                sampleScale: safeScale,
                blockStartWrite: blockStartWrite,
                maxLag: maxAvailableLag
            )
            if !hasLockedLag || search.correlation > lockedCorr + 0.08 || lockedCorr < Self.correlationReleaseThreshold {
                if search.correlation >= Self.correlationReleaseThreshold {
                    if !hasLockedLag || abs(search.lag - lockedLag) > filterLength / 2 {
                        nlmsWeights.initialize(repeating: 0.0, count: filterLength)
                    }
                    lockedLag = search.lag
                    lockedCorr = search.correlation
                    hasLockedLag = true
                }
            } else {
                lockedCorr = computeCorrelationAtLag(
                    channels: channels,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    sampleScale: safeScale,
                    blockStartWrite: blockStartWrite,
                    lag: lockedLag
                )
            }
        } else {
            lockedCorr = computeCorrelationAtLag(
                channels: channels,
                channelCount: channelCount,
                frameCount: frameCount,
                sampleScale: safeScale,
                blockStartWrite: blockStartWrite,
                lag: lockedLag
            )
        }

        // 4. Hysteresis check: engage residual fallback only when correlated echo exceeds target attenuation.
        let echoToFarRatio = micPreRMS / max(farRMS, 1e-6)
        let shouldEngage: Bool
        if fallbackActiveRT {
            shouldEngage = hasLockedLag && echoToFarRatio >= Self.residualReleaseRatio && (lockedCorr >= Self.correlationReleaseThreshold || hasERLESample)
        } else {
            shouldEngage = hasLockedLag && lockedCorr >= Self.correlationEngageThreshold && echoToFarRatio >= Self.residualEngageRatio
        }
        fallbackActiveRT = shouldEngage
        residualFallbackFlag.storeRelaxed(shouldEngage ? 1 : 0)

        guard shouldEngage else {
            clipRatioBits.storeRelaxed(computeClipRatio(channels: channels, channelCount: channelCount, frameCount: frameCount, sampleScale: safeScale).bitPattern)
            updateHowlingHistoryRT(blockRMS: micPreRMS)
            return
        }

        // 5. Run time-aligned 32-tap NLMS adaptive filter with double-talk weight freeze and soft limiter.
        let baseLag = max(0, lockedLag - Self.preLagOffset)
        let weights = nlmsWeights
        let history = farEndHistory
        let mask = historyMask
        let taps = filterLength
        let isLikelyDoubleTalkBlock = micPreRMS > farRMS * 1.15 && (!hasERLESample || smoothedERLEdB < 6.0)

        var postEnergy: Double = 0.0
        var clippedSamples = 0
        var totalSamples = 0

        for i in 0..<frameCount {
            let refBasePos = blockStartWrite + i - baseLag

            // Predicted echo yHat = sum(w[k] * x[k]) and reference energy ||x||^2.
            var yHat: Float = 0.0
            var xEnergy: Float = 0.0
            for k in 0..<taps {
                let xk = history[(refBasePos - k) & mask]
                yHat += weights[k] * xk
                xEnergy += xk * xk
            }
            if !yHat.isFinite {
                yHat = 0.0
                weights.initialize(repeating: 0.0, count: taps)
            }

            // Compute mono mic sample for adaptation error signal.
            let micMono: Float
            if channelCount == 1 {
                micMono = MumboAudioDSPHelpers.sanitizeUnitSample(channels[0][i] * safeScale)
            } else {
                var sum: Float = 0.0
                for ch in 0..<channelCount {
                    sum += MumboAudioDSPHelpers.sanitizeUnitSample(channels[ch][i] * safeScale)
                }
                micMono = sum / Float(channelCount)
            }

            let errorMono = micMono - yHat
            let absYHat = abs(yHat)
            let isSampleDoubleTalk = isLikelyDoubleTalkBlock || (absYHat > 0.015 && abs(errorMono) > 2.4 * absYHat)

            // Freeze NLMS weights during double-talk to prevent divergence / speech distortion.
            if !isSampleDoubleTalk && xEnergy > 1e-6 {
                let step = (Self.nlmsStepSize * errorMono) / (xEnergy + Self.nlmsRegularization)
                if step.isFinite {
                    for k in 0..<taps {
                        let xk = history[(refBasePos - k) & mask]
                        var nextW = weights[k] + step * xk
                        if !nextW.isFinite {
                            nextW = 0.0
                        } else if nextW > 2.0 {
                            nextW = 2.0
                        } else if nextW < -2.0 {
                            nextW = -2.0
                        }
                        weights[k] = nextW
                    }
                }
            }

            // Apply echo estimate subtraction + soft ceiling across all channels.
            var outMonoSum: Float = 0.0
            for ch in 0..<channelCount {
                let rawIn = MumboAudioDSPHelpers.sanitizeUnitSample(channels[ch][i] * safeScale)
                let cancelled = rawIn - yHat
                let limited = Self.softLimit(cancelled)
                if !limited.isFinite || abs(limited) >= 0.99 {
                    clippedSamples += 1
                }
                totalSamples += 1
                channels[ch][i] = limited * invScale
                outMonoSum += limited
            }
            let outMono = outMonoSum / Float(channelCount)
            postEnergy += Double(outMono * outMono)
        }

        // 6. Publish lock-free telemetry (ERLE dB, clipping ratio, howling detection).
        let blockERLE = Float(10.0 * log10(max(preEnergy, 1e-12) / max(postEnergy, 1e-12)))
        let clampedERLE = blockERLE.isFinite ? max(-24.0, min(60.0, blockERLE)) : 0.0
        if hasERLESample {
            smoothedERLEdB = 0.65 * smoothedERLEdB + 0.35 * clampedERLE
        } else {
            smoothedERLEdB = clampedERLE
            hasERLESample = true
        }
        erleDBBits.storeRelaxed(smoothedERLEdB.bitPattern)

        let clipRatio: Float = totalSamples > 0 ? Float(Double(clippedSamples) / Double(totalSamples)) : 0.0
        clipRatioBits.storeRelaxed(clipRatio.bitPattern)

        let micPostRMS = Float((postEnergy / Double(frameCount)).squareRoot())
        updateHowlingHistoryRT(blockRMS: micPostRMS)
    }

    @inline(__always)
    private static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0.0 }
        let absVal = abs(sample)
        if absVal <= softLimitKnee {
            return sample
        }
        let excess = absVal - softLimitKnee
        let headroom = softLimitCeiling - softLimitKnee
        let compressed = softLimitKnee + headroom * tanhf(excess / max(headroom, 1e-4))
        return sample >= 0.0 ? compressed : -compressed
    }

    private func estimateLag(
        channelCount: Int,
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        frameCount: Int,
        sampleScale: Float,
        blockStartWrite: Int,
        maxLag: Int
    ) -> (lag: Int, correlation: Float) {
        let coarseStride = 4
        let sampleStride = max(1, frameCount / 96)
        var bestLag = 0
        var bestCorr: Float = 0.0

        var lag = 0
        while lag <= maxLag {
            let corr = computeCorrelationAtLag(
                channels: channels,
                channelCount: channelCount,
                frameCount: frameCount,
                sampleScale: sampleScale,
                blockStartWrite: blockStartWrite,
                lag: lag,
                sampleStride: sampleStride
            )
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
            lag += coarseStride
        }

        let refineStart = max(0, bestLag - coarseStride)
        let refineEnd = min(maxLag, bestLag + coarseStride)
        if refineEnd >= refineStart {
            for candidate in refineStart...refineEnd {
                let corr = computeCorrelationAtLag(
                    channels: channels,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    sampleScale: sampleScale,
                    blockStartWrite: blockStartWrite,
                    lag: candidate,
                    sampleStride: max(1, frameCount / 160)
                )
                if corr > bestCorr {
                    bestCorr = corr
                    bestLag = candidate
                }
            }
        }
        return (bestLag, bestCorr)
    }

    private func computeCorrelationAtLag(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleScale: Float,
        blockStartWrite: Int,
        lag: Int,
        sampleStride: Int = 2
    ) -> Float {
        let stride = max(1, sampleStride)
        var dot: Double = 0.0
        var eFar: Double = 0.0
        var eMic: Double = 0.0
        var i = 0
        while i < frameCount {
            let far = Double(farEndHistory[(blockStartWrite + i - lag) & historyMask])
            let mic: Double
            if channelCount == 1 {
                mic = Double(MumboAudioDSPHelpers.sanitizeUnitSample(channels[0][i] * sampleScale))
            } else {
                var sum: Float = 0.0
                for ch in 0..<channelCount {
                    sum += MumboAudioDSPHelpers.sanitizeUnitSample(channels[ch][i] * sampleScale)
                }
                mic = Double(sum / Float(channelCount))
            }
            dot += far * mic
            eFar += far * far
            eMic += mic * mic
            i += stride
        }
        let denom = (eFar * eMic).squareRoot()
        guard denom > 1e-12 else { return 0.0 }
        let ratio = abs(dot) / denom
        return ratio.isFinite ? Float(min(1.0, max(0.0, ratio))) : 0.0
    }

    private func computeClipRatio(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleScale: Float
    ) -> Float {
        var clipped = 0
        let total = channelCount * frameCount
        guard total > 0 else { return 0.0 }
        for ch in 0..<channelCount {
            let ptr = channels[ch]
            for i in 0..<frameCount {
                let s = ptr[i] * sampleScale
                if !s.isFinite || abs(s) >= 0.99 {
                    clipped += 1
                }
            }
        }
        return Float(Double(clipped) / Double(total))
    }

    private func updateHowlingHistoryRT(blockRMS: Float) {
        let safeRMS = blockRMS.isFinite ? max(0.0, blockRMS) : 0.0
        blockRMSHistory[howlingHistoryHead] = safeRMS
        howlingHistoryHead = (howlingHistoryHead + 1) % Self.howlingHistoryCapacity
        howlingHistoryCount = min(Self.howlingHistoryCapacity, howlingHistoryCount + 1)

        guard howlingHistoryCount >= 4 else {
            howlingFlag.storeRelaxed(0)
            return
        }

        let oldestIndex = (howlingHistoryHead - howlingHistoryCount + Self.howlingHistoryCapacity) % Self.howlingHistoryCapacity
        let newestIndex = (howlingHistoryHead - 1 + Self.howlingHistoryCapacity) % Self.howlingHistoryCapacity
        let firstRMS = Double(blockRMSHistory[oldestIndex])
        let lastRMS = Double(blockRMSHistory[newestIndex])

        let detected: Bool
        if lastRMS < 0.08 {
            detected = false
        } else if firstRMS <= 1e-6 {
            detected = lastRMS >= 0.25
        } else {
            detected = (lastRMS / firstRMS) >= 2.0
        }
        howlingFlag.storeRelaxed(detected ? 1 : 0)
    }

    private func clearInternalStateRT() {
        farEndHistory.initialize(repeating: 0.0, count: historyCapacity)
        nlmsWeights.initialize(repeating: 0.0, count: filterLength)
        blockRMSHistory.initialize(repeating: 0.0, count: Self.howlingHistoryCapacity)
        historyWritePos = 0
        historyValidCount = 0
        lockedLag = 0
        lockedCorr = 0.0
        hasLockedLag = false
        fallbackActiveRT = false
        smoothedERLEdB = 0.0
        hasERLESample = false
        howlingHistoryCount = 0
        howlingHistoryHead = 0
    }
}

// MARK: - Multichannel Soundcard Input Mapping (Issue #319 / #28)

public enum MumboInputChannelMappingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Pass input channels through untouched (default safe behavior).
    case stereoMix = "stereo_mix"
    /// Route a single 1-based hardware channel (`1..N`) to all capture channels.
    case mono = "mono"
    /// Route an explicit pair of 1-based hardware channels (`L`, `R` in `1..N`).
    case stereoPair = "stereo_pair"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stereoMix: return "Default / Stereo Mix"
        case .mono: return "Mono Channel"
        case .stereoPair: return "Stereo Pair"
        }
    }

    var atomicCode: UInt32 {
        switch self {
        case .stereoMix: return 0
        case .mono: return 1
        case .stereoPair: return 2
        }
    }

    static func fromAtomicCode(_ code: UInt32) -> MumboInputChannelMappingMode {
        switch code {
        case 1: return .mono
        case 2: return .stereoPair
        default: return .stereoMix
        }
    }
}

/// Persisted multichannel soundcard input channel selection using 1-based indices (`1..N`).
/// Out-of-range indices are always clamped safely before indexing any hardware or PCM buffer.
public struct MumboInputChannelMapping: Codable, Equatable, Hashable, Sendable {
    public static let `default` = MumboInputChannelMapping()
    public static let maxAllowedChannelIndex = 128

    public var mode: MumboInputChannelMappingMode
    /// 1-based channel index used when `mode == .mono`.
    public var monoChannel: Int
    /// 1-based left channel index used when `mode == .stereoPair`.
    public var stereoLeftChannel: Int
    /// 1-based right channel index used when `mode == .stereoPair`.
    public var stereoRightChannel: Int

    public init(
        mode: MumboInputChannelMappingMode = .stereoMix,
        monoChannel: Int = 1,
        stereoLeftChannel: Int = 1,
        stereoRightChannel: Int = 2
    ) {
        self.mode = mode
        self.monoChannel = Self.clampIndex(monoChannel, deviceChannelCount: Self.maxAllowedChannelIndex)
        self.stereoLeftChannel = Self.clampIndex(stereoLeftChannel, deviceChannelCount: Self.maxAllowedChannelIndex)
        self.stereoRightChannel = Self.clampIndex(stereoRightChannel, deviceChannelCount: Self.maxAllowedChannelIndex)
    }

    /// Clamps a 1-based channel index into `1...max(1, min(deviceChannelCount, maxAllowedChannelIndex))`.
    @inline(__always)
    public static func clampIndex(_ index: Int, deviceChannelCount: Int) -> Int {
        let upper = max(1, min(maxAllowedChannelIndex, deviceChannelCount))
        return max(1, min(upper, index))
    }

    /// Returns a copy whose channel indices are strictly valid for `deviceChannelCount`.
    public func clamped(forDeviceChannelCount deviceChannelCount: Int) -> MumboInputChannelMapping {
        let safeCount = max(1, deviceChannelCount)
        return MumboInputChannelMapping(
            mode: mode,
            monoChannel: Self.clampIndex(monoChannel, deviceChannelCount: safeCount),
            stereoLeftChannel: Self.clampIndex(stereoLeftChannel, deviceChannelCount: safeCount),
            stereoRightChannel: Self.clampIndex(stereoRightChannel, deviceChannelCount: safeCount)
        )
    }

    /// Computes safe 0-based channel indices guaranteed to be inside `0..<max(1, sourceChannelCount)`.
    @inline(__always)
    public func resolvedZeroBasedIndices(forSourceChannelCount sourceChannelCount: Int) -> (left: Int, right: Int) {
        let upper = max(1, sourceChannelCount)
        switch mode {
        case .stereoMix:
            return (0, min(1, upper - 1))
        case .mono:
            let ch = Self.clampIndex(monoChannel, deviceChannelCount: upper) - 1
            return (ch, ch)
        case .stereoPair:
            let left = Self.clampIndex(stereoLeftChannel, deviceChannelCount: upper) - 1
            let right = Self.clampIndex(stereoRightChannel, deviceChannelCount: upper) - 1
            return (left, right)
        }
    }

    /// Lock-free, zero-allocation real-time channel remapping in place across non-interleaved buffers.
    /// When `mode == .stereoMix`, returns immediately with zero writes.
    /// Always clamps indices against the live `sourceChannelCount` so sudden device channel drops never crash.
    @inline(__always)
    public func applyInPlaceNonInterleaved(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        sourceChannelCount: Int,
        frameCount: Int
    ) {
        guard sourceChannelCount > 0, frameCount > 0 else { return }
        switch mode {
        case .stereoMix:
            return
        case .mono:
            let srcIndex = Self.clampIndex(monoChannel, deviceChannelCount: sourceChannelCount) - 1
            let src = channels[srcIndex]
            let destChannels = min(sourceChannelCount, MumboAudioDSPHelpers.maxSupportedChannels)
            for i in 0..<frameCount {
                let sample = src[i].isFinite ? src[i] : 0.0
                for ch in 0..<destChannels {
                    channels[ch][i] = sample
                }
            }
        case .stereoPair:
            let leftIndex = Self.clampIndex(stereoLeftChannel, deviceChannelCount: sourceChannelCount) - 1
            let rightIndex = Self.clampIndex(stereoRightChannel, deviceChannelCount: sourceChannelCount) - 1
            let srcL = channels[leftIndex]
            let srcR = channels[rightIndex]
            if sourceChannelCount == 1 {
                let dst = channels[0]
                for i in 0..<frameCount {
                    let l = srcL[i].isFinite ? srcL[i] : 0.0
                    let r = srcR[i].isFinite ? srcR[i] : 0.0
                    dst[i] = 0.5 * (l + r)
                }
            } else {
                let dstL = channels[0]
                let dstR = channels[1]
                // Read both source samples into registers first so swapped pairs (e.g. L=2, R=1) never alias.
                for i in 0..<frameCount {
                    let l = srcL[i].isFinite ? srcL[i] : 0.0
                    let r = srcR[i].isFinite ? srcR[i] : 0.0
                    dstL[i] = l
                    dstR[i] = r
                }
            }
        }
    }
}

/// Lock-free atomic wrapper sharing `MumboInputChannelMapping` between UI/control threads
/// and the real-time capture audio callback thread.
public final class MumboAtomicInputChannelMapping: @unchecked Sendable {
    private let modeAtomic = MumboAtomicU32(MumboInputChannelMappingMode.stereoMix.atomicCode)
    private let monoAtomic = MumboAtomicU32(1)
    private let leftAtomic = MumboAtomicU32(1)
    private let rightAtomic = MumboAtomicU32(2)
    private let deviceChannelsAtomic = MumboAtomicU32(2)

    public init(initial: MumboInputChannelMapping = .default, deviceChannelCount: Int = 2) {
        update(initial, deviceChannelCount: deviceChannelCount)
    }

    public func update(_ mapping: MumboInputChannelMapping, deviceChannelCount: Int) {
        let safeDeviceChannels = max(1, min(MumboInputChannelMapping.maxAllowedChannelIndex, deviceChannelCount))
        let clamped = mapping.clamped(forDeviceChannelCount: safeDeviceChannels)
        deviceChannelsAtomic.storeRelaxed(UInt32(safeDeviceChannels))
        monoAtomic.storeRelaxed(UInt32(clamped.monoChannel))
        leftAtomic.storeRelaxed(UInt32(clamped.stereoLeftChannel))
        rightAtomic.storeRelaxed(UInt32(clamped.stereoRightChannel))
        modeAtomic.storeRelease(clamped.mode.atomicCode)
    }

    @inline(__always)
    public func load() -> MumboInputChannelMapping {
        let mode = MumboInputChannelMappingMode.fromAtomicCode(modeAtomic.loadAcquire())
        let mono = Int(monoAtomic.loadRelaxed())
        let left = Int(leftAtomic.loadRelaxed())
        let right = Int(rightAtomic.loadRelaxed())
        return MumboInputChannelMapping(
            mode: mode,
            monoChannel: mono,
            stereoLeftChannel: left,
            stereoRightChannel: right
        )
    }

    public var deviceChannelCount: Int {
        max(1, Int(deviceChannelsAtomic.loadRelaxed()))
    }
}

// MARK: - Built-In Zero-IPC Per-Remote Pre-Mix DSP Pool (ADR 0005 Phase 2 / Issue #319)

public struct MumboBuiltinBiquadCoeffs: Equatable, Sendable {
    public var b0: Float
    public var b1: Float
    public var b2: Float
    public var a1: Float
    public var a2: Float

    public static let identity = MumboBuiltinBiquadCoeffs(b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)

    public init(b0: Float = 1.0, b1: Float = 0.0, b2: Float = 0.0, a1: Float = 0.0, a2: Float = 0.0) {
        self.b0 = b0.isFinite ? b0 : 1.0
        self.b1 = b1.isFinite ? b1 : 0.0
        self.b2 = b2.isFinite ? b2 : 0.0
        self.a1 = a1.isFinite ? a1 : 0.0
        self.a2 = a2.isFinite ? a2 : 0.0
    }

    public static func highPass(sampleRate: Float, frequency: Float, q: Float = 0.70710678) -> MumboBuiltinBiquadCoeffs {
        let sr = max(8_000.0, sampleRate.isFinite ? sampleRate : 48_000.0)
        let freq = max(20.0, min(sr * 0.45, frequency.isFinite ? frequency : 80.0))
        let safeQ = max(0.3, min(10.0, q.isFinite ? q : 0.70710678))
        let omega = 2.0 * Float.pi * freq / sr
        let sinW = sinf(omega)
        let cosW = cosf(omega)
        let alpha = sinW / (2.0 * safeQ)
        let a0 = 1.0 + alpha
        return MumboBuiltinBiquadCoeffs(
            b0: ((1.0 + cosW) * 0.5) / a0,
            b1: (-(1.0 + cosW)) / a0,
            b2: ((1.0 + cosW) * 0.5) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    public static func peakingEQ(
        sampleRate: Float,
        frequency: Float,
        gainDB: Float,
        q: Float = 1.0
    ) -> MumboBuiltinBiquadCoeffs {
        let sr = max(8_000.0, sampleRate.isFinite ? sampleRate : 48_000.0)
        let freq = max(20.0, min(sr * 0.45, frequency.isFinite ? frequency : 2_500.0))
        let safeGain = max(-18.0, min(18.0, gainDB.isFinite ? gainDB : 0.0))
        let safeQ = max(0.3, min(10.0, q.isFinite ? q : 1.0))
        let amp = powf(10.0, safeGain / 40.0)
        let omega = 2.0 * Float.pi * freq / sr
        let sinW = sinf(omega)
        let cosW = cosf(omega)
        let alpha = sinW / (2.0 * safeQ)
        let a0 = 1.0 + alpha / amp
        return MumboBuiltinBiquadCoeffs(
            b0: (1.0 + alpha * amp) / a0,
            b1: (-2.0 * cosW) / a0,
            b2: (1.0 - alpha * amp) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha / amp) / a0
        )
    }
}

private struct MumboBuiltinBiquadState {
    var z1: Float = 0.0
    var z2: Float = 0.0

    @inline(__always)
    mutating func process(_ x: Float, coeffs c: MumboBuiltinBiquadCoeffs) -> Float {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        if !y.isFinite || !z1.isFinite || !z2.isFinite {
            z1 = 0.0
            z2 = 0.0
            return 0.0
        }
        return y
    }

    mutating func reset() {
        z1 = 0.0
        z2 = 0.0
    }
}

/// Immutable DSP snapshot for a single `remote:<identity>` built-in track slot.
/// Published from the control thread via `MumboLockFreeSnapshotSlot` hazard pointers.
public final class MumboPerRemoteTrackParams: Sendable {
    public let trackKey: String
    public let gain: Float
    public let bypassed: Bool
    public let hpfCoeffs: MumboBuiltinBiquadCoeffs
    public let midCoeffs: MumboBuiltinBiquadCoeffs
    public let sidechainSourceSlot: Int // -1 = disabled, 0 = local input, 1..8 = remote track
    public let duckerThresholdLinear: Float
    public let duckerRatio: Float
    public let targetActive: Bool

    public init(
        identity: String,
        sampleRateHz: Float = 48_000.0,
        gain: Float = 1.0,
        bypassed: Bool = false,
        hpfHz: Float = 80.0,
        midFreqHz: Float = 3_000.0,
        midGainDB: Float = 0.0,
        midQ: Float = 1.0,
        sidechainSourceSlot: Int = -1,
        duckerThresholdLinear: Float = 0.08,
        duckerRatio: Float = 4.0,
        targetActive: Bool = true
    ) {
        self.trackKey = MumboTrackKey.remoteUser(identity: identity).rawKey
        self.gain = gain.isFinite ? max(0.0, min(4.0, gain)) : 1.0
        self.bypassed = bypassed
        self.hpfCoeffs = MumboBuiltinBiquadCoeffs.highPass(sampleRate: sampleRateHz, frequency: hpfHz)
        self.midCoeffs = abs(midGainDB) > 0.001
            ? MumboBuiltinBiquadCoeffs.peakingEQ(sampleRate: sampleRateHz, frequency: midFreqHz, gainDB: midGainDB, q: midQ)
            : .identity
        self.sidechainSourceSlot = sidechainSourceSlot
        self.duckerThresholdLinear = duckerThresholdLinear.isFinite ? max(0.001, min(0.95, duckerThresholdLinear)) : 0.08
        self.duckerRatio = duckerRatio.isFinite ? max(1.0, min(20.0, duckerRatio)) : 4.0
        self.targetActive = targetActive
    }
}

private final class MumboPerRemoteSlotDSPState {
    private let rampStep: Float
    private let attackCoeff: Float
    private let releaseCoeff: Float

    private var hpfL = MumboBuiltinBiquadState()
    private var hpfR = MumboBuiltinBiquadState()
    private var midL = MumboBuiltinBiquadState()
    private var midR = MumboBuiltinBiquadState()
    private var env: Float = 0.0
    private let rampBits = MumboAtomicU32(Float(0.0).bitPattern)
    private var rtRamp: Float = 0.0
    private var lastDuckGainBits = MumboAtomicU32(Float(1.0).bitPattern)

    init(sampleRateHz: Float = 48_000.0, rampFrames: Int = 128) {
        let sr = max(8_000.0, sampleRateHz)
        self.rampStep = 1.0 / Float(max(1, rampFrames))
        self.attackCoeff = expf(-1.0 / (0.005 * sr))
        self.releaseCoeff = expf(-1.0 / (0.080 * sr))
    }

    var currentGainRamp: Float {
        let v = Float(bitPattern: rampBits.loadRelaxed())
        return v.isFinite ? max(0.0, min(1.0, v)) : 0.0
    }

    var lastDuckGain: Float {
        let v = Float(bitPattern: lastDuckGainBits.loadRelaxed())
        return v.isFinite ? max(0.0, min(1.0, v)) : 1.0
    }

    func reset() {
        hpfL.reset()
        hpfR.reset()
        midL.reset()
        midR.reset()
        env = 0.0
        rtRamp = 0.0
        rampBits.storeRelaxed(Float(0.0).bitPattern)
        lastDuckGainBits.storeRelaxed(Float(1.0).bitPattern)
    }

    @inline(__always)
    func process(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        params: MumboPerRemoteTrackParams,
        ownEnvelopeSlot: Int,
        envelopeBits: UnsafeMutablePointer<Int32>,
        envelopeSlotCount: Int,
        safeMode: Bool
    ) {
        guard frameCount > 0 else { return }

        // Safe Mode fast path: pass audio through unmodified with zero DSP cost.
        if safeMode {
            lastDuckGainBits.storeRelaxed(Float(1.0).bitPattern)
            return
        }

        // Pre-fader RMS envelope publish into fixed raw atomic pool (zero ARC, zero alloc).
        var preSumSq: Float = 0.0
        for i in 0..<frameCount {
            let l = MumboAudioDSPHelpers.sanitizeUnitSample(left[i])
            let r = MumboAudioDSPHelpers.sanitizeUnitSample(right[i])
            preSumSq += 0.5 * (l * l + r * r)
        }
        let preRMS = sqrtf(preSumSq / Float(frameCount))
        if ownEnvelopeSlot >= 0 && ownEnvelopeSlot < envelopeSlotCount {
            let safeRMS = preRMS.isFinite ? max(0.0, min(1.0, preRMS)) : 0.0
            MumboLockFreeAtomics.storeFloat(safeRMS, to: envelopeBits.advanced(by: ownEnvelopeSlot))
        }

        let scSlot = params.sidechainSourceSlot
        let keyRMS: Float
        if scSlot >= 0 && scSlot < envelopeSlotCount {
            let loaded = MumboLockFreeAtomics.loadFloat(envelopeBits.advanced(by: scSlot))
            keyRMS = loaded.isFinite ? max(0.0, min(1.0, loaded)) : 0.0
        } else {
            keyRMS = 0.0
        }

        let targetRamp: Float = params.targetActive ? 1.0 : 0.0
        let slope = 1.0 - (1.0 / params.duckerRatio)
        let threshold = params.duckerThresholdLinear
        let gain = params.gain
        let bypassed = params.bypassed
        let hpfC = params.hpfCoeffs
        let midC = params.midCoeffs
        let atk = attackCoeff
        let rel = releaseCoeff
        let rStep = rampStep
        let useDucker = scSlot >= 0 && slope > 0.0

        var localEnv = env
        var localRamp = rtRamp
        var endDuckGain: Float = 1.0

        for i in 0..<frameCount {
            // Click-free linear ramp for participant join/leave/re-subscribe.
            if localRamp < targetRamp {
                localRamp = min(targetRamp, localRamp + rStep)
            } else if localRamp > targetRamp {
                localRamp = max(targetRamp, localRamp - rStep)
            }

            let duckGain: Float
            if useDucker && !bypassed {
                let coeff = keyRMS > localEnv ? atk : rel
                localEnv = coeff * localEnv + (1.0 - coeff) * keyRMS
                if localEnv > threshold {
                    duckGain = max(0.063095734, powf(localEnv / threshold, -slope))
                } else {
                    duckGain = 1.0
                }
            } else {
                localEnv = rel * localEnv
                duckGain = 1.0
            }
            endDuckGain = duckGain

            let inL = MumboAudioDSPHelpers.sanitizeUnitSample(left[i])
            let inR = MumboAudioDSPHelpers.sanitizeUnitSample(right[i])

            if bypassed {
                left[i] = inL * localRamp
                right[i] = inR * localRamp
            } else {
                let eqL = midL.process(hpfL.process(inL, coeffs: hpfC), coeffs: midC)
                let eqR = midR.process(hpfR.process(inR, coeffs: hpfC), coeffs: midC)
                let totalGain = gain * duckGain * localRamp
                left[i] = MumboAudioDSPHelpers.sanitizeUnitSample(eqL * totalGain)
                right[i] = MumboAudioDSPHelpers.sanitizeUnitSample(eqR * totalGain)
            }
        }

        env = localEnv
        rtRamp = localRamp
        rampBits.storeRelaxed(localRamp.bitPattern)
        lastDuckGainBits.storeRelaxed(endDuckGain.bitPattern)
    }
}

/// Fixed-capacity (`<= 8` remote tracks) built-in pre-mix DSP pool for macOS desktop.
///
/// Real-time audio thread guarantees:
/// - Zero locks (`NSLock`, `os_unfair_lock`, etc.).
/// - Zero heap allocations or Swift array resizing.
/// - Zero ObjC messaging.
/// - Safe Mode fallback bypasses all DSP instantaneously via relaxed atomic flag.
public final class MumboPerRemoteDSPTrackPool: @unchecked Sendable {
    public static let defaultMaxTracks = 8
    public static let defaultRampFrames = 128

    public let maxTracks: Int
    public let sampleRateHz: Float
    public let rampFrames: Int

    // Pre-allocated fixed storage (never resized after init).
    private let paramSlots: [MumboLockFreeSnapshotSlot<MumboPerRemoteTrackParams>]
    private let dspStates: [MumboPerRemoteSlotDSPState]
    /// Fixed raw atomic envelope pool: slot `0` = local `input`, slots `1...maxTracks` = remote tracks.
    private let envelopeSlotCount: Int
    private let envelopeBits: UnsafeMutablePointer<Int32>
    private let safeModeAtomic = MumboAtomicU32(0)

    // Control-thread bookkeeping only (never touched from audio callback threads).
    private let controlLock = NSLock()
    private var slotByIdentity: [String: Int] = [:]
    private var identityBySlot: [String?]

    public init(
        maxTracks: Int = defaultMaxTracks,
        sampleRateHz: Float = 48_000.0,
        rampFrames: Int = defaultRampFrames
    ) {
        let cap = max(1, min(Self.defaultMaxTracks, maxTracks))
        let sr = max(8_000.0, sampleRateHz.isFinite ? sampleRateHz : 48_000.0)
        let rFrames = max(1, rampFrames)

        self.maxTracks = cap
        self.sampleRateHz = sr
        self.rampFrames = rFrames
        self.paramSlots = (0..<cap).map { _ in MumboLockFreeSnapshotSlot<MumboPerRemoteTrackParams>(initial: nil) }
        self.dspStates = (0..<cap).map { _ in MumboPerRemoteSlotDSPState(sampleRateHz: sr, rampFrames: rFrames) }
        self.envelopeSlotCount = cap + 1
        self.envelopeBits = .allocate(capacity: cap + 1)
        self.envelopeBits.initialize(repeating: 0, count: cap + 1)
        self.identityBySlot = Array(repeating: nil, count: cap)
    }

    deinit {
        envelopeBits.deinitialize(count: envelopeSlotCount)
        envelopeBits.deallocate()
    }

    public var isSafeModeEnabled: Bool {
        safeModeAtomic.loadAcquire() != 0
    }

    public var activeTrackCount: Int {
        controlLock.lock()
        defer { controlLock.unlock() }
        return slotByIdentity.count
    }

    public var assignedIdentities: [String] {
        controlLock.lock()
        defer { controlLock.unlock() }
        return slotByIdentity.keys.sorted()
    }

    public func slotIndex(forIdentity identity: String) -> Int? {
        controlLock.lock()
        defer { controlLock.unlock() }
        return slotByIdentity[identity]
    }

    /// Toggles Safe Mode fallback immediately on the audio thread.
    /// When enabled, audio passes unmodified with zero DSP processing or clicks.
    public func setSafeMode(_ enabled: Bool) {
        safeModeAtomic.storeRelease(enabled ? 1 : 0)
        if enabled {
            for idx in 0..<envelopeSlotCount {
                MumboLockFreeAtomics.storeFloat(0.0, to: envelopeBits.advanced(by: idx))
            }
        }
    }

    /// Updates local microphone pre-fader RMS envelope (slot `0`) lock-free.
    @inline(__always)
    public func setLocalInputPreFaderRMS(_ rms: Float) {
        let clamped = rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0
        MumboLockFreeAtomics.storeFloat(clamped, to: envelopeBits)
    }

    /// Assigns an existing or free slot (up to `maxTracks = 8`) for `remote:<identity>`.
    /// Returns `nil` cleanly when all 8 slots are occupied (never crashes or grows unboundedly).
    @discardableResult
    public func assignOrUpdateTrack(identity: String, params: MumboPerRemoteTrackParams) -> Int? {
        let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        controlLock.lock()
        defer { controlLock.unlock() }

        if let existing = slotByIdentity[trimmed] {
            paramSlots[existing].publish(params)
            return existing
        }
        guard let freeSlot = identityBySlot.firstIndex(where: { $0 == nil }) else {
            return nil
        }
        identityBySlot[freeSlot] = trimmed
        slotByIdentity[trimmed] = freeSlot
        paramSlots[freeSlot].publish(params)
        return freeSlot
    }

    /// Initiates a click-free fade-out (`targetActive = false`) and frees the slot for reuse.
    @discardableResult
    public func removeTrack(identity: String) -> Bool {
        let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        controlLock.lock()
        defer { controlLock.unlock() }

        guard let slot = slotByIdentity.removeValue(forKey: trimmed) else {
            return false
        }
        identityBySlot[slot] = nil
        let fadeOut = MumboPerRemoteTrackParams(
            identity: trimmed,
            sampleRateHz: sampleRateHz,
            gain: 0.0,
            bypassed: true,
            sidechainSourceSlot: -1,
            targetActive: false
        )
        paramSlots[slot].publish(fadeOut)
        MumboLockFreeAtomics.storeFloat(0.0, to: envelopeBits.advanced(by: slot + 1))
        return true
    }

    /// Removes all active tracks cleanly (initiating fade-out snapshots).
    public func clearAll() {
        controlLock.lock()
        let ids = Array(slotByIdentity.keys)
        controlLock.unlock()
        for id in ids {
            removeTrack(identity: id)
        }
    }

    /// Control-thread reclamation of retired hazard-pointer snapshots.
    @discardableResult
    public func reclaimRetired() -> Int {
        var total = 0
        for slot in paramSlots {
            total += slot.reclaimRetired()
        }
        return total
    }

    public func retiredCount() -> Int {
        var total = 0
        for slot in paramSlots {
            total += slot.retiredCount
        }
        return total
    }

    public func currentGainRamp(slotIndex: Int) -> Float {
        guard slotIndex >= 0 && slotIndex < maxTracks else { return 0.0 }
        return dspStates[slotIndex].currentGainRamp
    }

    public func lastDuckGain(slotIndex: Int) -> Float {
        guard slotIndex >= 0 && slotIndex < maxTracks else { return 1.0 }
        return dspStates[slotIndex].lastDuckGain
    }

    /// Resets a slot's internal filter/ramp state when strictly idle (tests / teardown).
    public func resetIdleSlot(_ slotIndex: Int) {
        guard slotIndex >= 0 && slotIndex < maxTracks else { return }
        dspStates[slotIndex].reset()
        MumboLockFreeAtomics.storeFloat(0.0, to: envelopeBits.advanced(by: slotIndex + 1))
    }

    /// Real-time audio thread API: processes one remote track slot in place.
    /// Zero locks, zero heap allocations, zero ObjC messaging.
    @inline(__always)
    public func processTrackInPlace(
        slotIndex: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard slotIndex >= 0 && slotIndex < maxTracks, frameCount > 0 else { return }
        let safeMode = safeModeAtomic.loadAcquire() != 0
        let state = dspStates[slotIndex]
        let envPtr = envelopeBits
        let envCount = envelopeSlotCount
        paramSlots[slotIndex].withCurrentSnapshot { params in
            guard let params else { return }
            state.process(
                left: left,
                right: right,
                frameCount: frameCount,
                params: params,
                ownEnvelopeSlot: slotIndex + 1,
                envelopeBits: envPtr,
                envelopeSlotCount: envCount,
                safeMode: safeMode
            )
        }
    }

    /// Real-time audio thread API: processes up to `maxTracks` stereo tracks and sums into `outputLeft`/`outputRight`.
    /// Zero locks, zero heap allocations, zero ObjC messaging.
    @inline(__always)
    public func processMix(
        trackLeft: UnsafePointer<UnsafeMutablePointer<Float>>,
        trackRight: UnsafePointer<UnsafeMutablePointer<Float>>,
        trackCount: Int,
        frameCount: Int,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>
    ) {
        guard frameCount > 0 else { return }
        for f in 0..<frameCount {
            outputLeft[f] = 0.0
            outputRight[f] = 0.0
        }
        let count = max(0, min(maxTracks, trackCount))
        guard count > 0 else { return }

        for idx in 0..<count {
            let l = trackLeft[idx]
            let r = trackRight[idx]
            processTrackInPlace(slotIndex: idx, left: l, right: r, frameCount: frameCount)
            for f in 0..<frameCount {
                outputLeft[f] += MumboAudioDSPHelpers.sanitizeUnitSample(l[f])
                outputRight[f] += MumboAudioDSPHelpers.sanitizeUnitSample(r[f])
            }
        }
        for f in 0..<frameCount {
            outputLeft[f] = MumboAudioDSPHelpers.sanitizeUnitSample(outputLeft[f])
            outputRight[f] = MumboAudioDSPHelpers.sanitizeUnitSample(outputRight[f])
        }
    }
}
