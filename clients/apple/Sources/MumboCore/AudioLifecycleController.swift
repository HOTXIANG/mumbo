import CMumboAtomics
import Foundation

// MARK: - Monotonic Clock & C11 Lock-Free Atomic Boxes

/// Returns monotonic uptime in nanoseconds using zero-lock, zero-allocation, zero-ObjC C clock reads.
@inline(__always)
public func mumboMonotonicNowNs() -> UInt64 {
    mumbo_monotonic_now_ns()
}

/// Safe `UInt64` elapsed subtraction returning `0` if `now < start`.
@inline(__always)
func mumboElapsedNs(from start: UInt64, to now: UInt64) -> UInt64 {
    now >= start ? now - start : 0
}

/// Safe `UInt64` addition saturating at `UInt64.max`.
@inline(__always)
func mumboSaturatingAddNs(_ base: UInt64, _ delta: UInt64) -> UInt64 {
    let (sum, overflow) = base.addingReportingOverflow(delta)
    return overflow ? UInt64.max : sum
}

/// Converts a finite positive duration in seconds to nanoseconds, clamping negatives/NaN to `0`
/// and `+infinity`/huge values safely without trapping.
@inline(__always)
func mumboSecondsToNs(_ seconds: TimeInterval) -> UInt64 {
    guard seconds.isFinite, seconds > 0 else { return 0 }
    let scaled = seconds * 1_000_000_000.0
    if scaled >= Double(UInt64.max) {
        return UInt64.max
    }
    return UInt64(scaled)
}

/// Single-allocation C11 atomic `UInt32` wrapper.
/// All reads and writes are lock-free, wait-free on ARM64/x86_64, zero-allocation, and zero-ObjC.
final class MumboAtomicU32: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<mumbo_atomic_u32_t>

    init(_ initialValue: UInt32 = 0) {
        storage = .allocate(capacity: 1)
        mumbo_atomic_u32_init(storage, initialValue)
    }

    deinit {
        storage.deallocate()
    }

    @inline(__always)
    func loadRelaxed() -> UInt32 {
        mumbo_atomic_u32_load_relaxed(storage)
    }

    @inline(__always)
    func loadAcquire() -> UInt32 {
        mumbo_atomic_u32_load_acquire(storage)
    }

    @inline(__always)
    func storeRelaxed(_ value: UInt32) {
        mumbo_atomic_u32_store_relaxed(storage, value)
    }

    @inline(__always)
    func storeRelease(_ value: UInt32) {
        mumbo_atomic_u32_store_release(storage, value)
    }

    @inline(__always)
    func exchangeAcqRel(_ value: UInt32) -> UInt32 {
        mumbo_atomic_u32_exchange_acq_rel(storage, value)
    }
}

/// Single-allocation C11 atomic `UInt64` wrapper.
/// All reads and writes are lock-free, wait-free on ARM64/x86_64, zero-allocation, and zero-ObjC.
final class MumboAtomicU64: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<mumbo_atomic_u64_t>

    init(_ initialValue: UInt64 = 0) {
        storage = .allocate(capacity: 1)
        mumbo_atomic_u64_init(storage, initialValue)
    }

    deinit {
        storage.deallocate()
    }

    @inline(__always)
    func loadRelaxed() -> UInt64 {
        mumbo_atomic_u64_load_relaxed(storage)
    }

    @inline(__always)
    func loadAcquire() -> UInt64 {
        mumbo_atomic_u64_load_acquire(storage)
    }

    @inline(__always)
    func storeRelaxed(_ value: UInt64) {
        mumbo_atomic_u64_store_relaxed(storage, value)
    }

    @inline(__always)
    func storeRelease(_ value: UInt64) {
        mumbo_atomic_u64_store_release(storage, value)
    }

    @inline(__always)
    @discardableResult
    func fetchAddRelaxed(_ delta: UInt64) -> UInt64 {
        mumbo_atomic_u64_fetch_add_relaxed(storage, delta)
    }

    @inline(__always)
    func fetchMaxRelaxed(_ candidate: UInt64) {
        mumbo_atomic_u64_fetch_max_relaxed(storage, candidate)
    }
}

// MARK: - In-Stream VAD / PTT Audio Gating

/// Capture transmission mode evaluated on the real-time audio thread.
public enum MumboInStreamTransmitMode: UInt32, CaseIterable, Codable, Sendable {
    case vad = 0
    case ptt = 1
    case continuous = 2

    public init(transmitMode: MumboTransmitMode) {
        switch transmitMode {
        case .vad: self = .vad
        case .ptt: self = .ptt
        case .continuous: self = .continuous
        }
    }
}

/// Policy controlling optional hardware microphone mute fallback alongside hot-mic in-stream gating.
public struct MumboHardwareMutePolicy: Codable, Equatable, Sendable {
    public static let defaultModeSwitchBlankingSeconds: TimeInterval = 0.15
    public static let `default` = MumboHardwareMutePolicy()

    /// When `false` (default), explicit mute keeps the capture track hot and zeroes PCM in-stream.
    /// When `true`, explicit mute also requests hardware mute via `setMicrophone(enabled: false)`.
    public var muteHardwareOnExplicitMute: Bool

    /// Optional prolonged closed-gate duration (in seconds) after which hardware mute may engage.
    /// `nil` disables automatic idle hardware mute to prevent first-syllable clipping.
    public var idleHardwareMuteAfterSeconds: TimeInterval?

    /// Brief blanking window (seconds) after switching transmit modes to prevent level jumps.
    public var modeSwitchBlankingSeconds: TimeInterval

    public init(
        muteHardwareOnExplicitMute: Bool = false,
        idleHardwareMuteAfterSeconds: TimeInterval? = nil,
        modeSwitchBlankingSeconds: TimeInterval = defaultModeSwitchBlankingSeconds
    ) {
        self.muteHardwareOnExplicitMute = muteHardwareOnExplicitMute
        if let idle = idleHardwareMuteAfterSeconds, idle.isFinite, idle > 0 {
            self.idleHardwareMuteAfterSeconds = idle
        } else {
            self.idleHardwareMuteAfterSeconds = nil
        }
        self.modeSwitchBlankingSeconds = modeSwitchBlankingSeconds.isFinite && modeSwitchBlankingSeconds > 0
            ? min(modeSwitchBlankingSeconds, 1.0)
            : 0.0
    }
}

/// Configuration for the lock-free, speech-only post-VAD AGC stage.
///
/// Design invariants:
/// - Runs strictly after the VAD gate opens (`gateOpen == true`).
/// - Averages RMS envelope only during active speech; completely freezes during closed-gate silence.
/// - Applies smooth attack/release gain slewing bounded to `[minGain, maxGain]`,
///   followed by `MumboMicGainLimiter.softLimit(_:)` and non-finite sanitization.
public struct MumboPostVADAGCConfig: Equatable, Sendable {
    public static let minSpeechRMS: Float = 1e-6
    public static let `default` = MumboPostVADAGCConfig()

    public let targetRMS: Float
    public let minGain: Float
    public let maxGain: Float
    public let envelopeTimeSeconds: Float
    public let attackTimeSeconds: Float
    public let releaseTimeSeconds: Float

    public init(
        targetRMS: Float = 0.18,
        minGain: Float = 0.25,
        maxGain: Float = 4.0,
        envelopeTimeSeconds: Float = 0.12,
        attackTimeSeconds: Float = 0.08,
        releaseTimeSeconds: Float = 0.35
    ) {
        let safeTarget = targetRMS.isFinite ? min(max(0.01, targetRMS), 0.85) : 0.18
        let safeMinGain = minGain.isFinite ? min(max(0.05, minGain), 1.0) : 0.25
        let safeMaxGain = maxGain.isFinite ? min(max(safeMinGain, maxGain), 8.0) : 4.0
        let safeEnv = envelopeTimeSeconds.isFinite ? min(max(0.01, envelopeTimeSeconds), 2.0) : 0.12
        let safeAttack = attackTimeSeconds.isFinite ? min(max(0.005, attackTimeSeconds), 2.0) : 0.08
        let safeRelease = releaseTimeSeconds.isFinite ? min(max(0.01, releaseTimeSeconds), 5.0) : 0.35
        self.targetRMS = safeTarget
        self.minGain = safeMinGain
        self.maxGain = safeMaxGain
        self.envelopeTimeSeconds = safeEnv
        self.attackTimeSeconds = safeAttack
        self.releaseTimeSeconds = safeRelease
    }
}

/// Snapshot of real-time metering and gate state read off the audio thread.
public struct MumboAudioGateMeterSnapshot: Equatable, Sendable {
    public let rawInputRMS: Float
    public let rawInputPeak: Float
    public let preMuteInputRMS: Float
    public let preMuteInputPeak: Float
    public let outputRMS: Float
    public let outputPeak: Float
    public let isGateOpen: Bool
    public let closedSinceUptimeNs: UInt64
    public let agcEnvelopeRMS: Float
    public let agcGain: Float
    public let isAGCActive: Bool

    public init(
        rawInputRMS: Float = 0.0,
        rawInputPeak: Float = 0.0,
        preMuteInputRMS: Float = 0.0,
        preMuteInputPeak: Float = 0.0,
        outputRMS: Float = 0.0,
        outputPeak: Float = 0.0,
        isGateOpen: Bool = false,
        closedSinceUptimeNs: UInt64 = 0,
        agcEnvelopeRMS: Float = 0.0,
        agcGain: Float = 1.0,
        isAGCActive: Bool = false
    ) {
        self.rawInputRMS = rawInputRMS
        self.rawInputPeak = rawInputPeak
        self.preMuteInputRMS = preMuteInputRMS
        self.preMuteInputPeak = preMuteInputPeak
        self.outputRMS = outputRMS
        self.outputPeak = outputPeak
        self.isGateOpen = isGateOpen
        self.closedSinceUptimeNs = closedSinceUptimeNs
        self.agcEnvelopeRMS = agcEnvelopeRMS
        self.agcGain = agcGain
        self.isAGCActive = isAGCActive
    }
}

/// Lock-free, zero-allocation, zero-ObjC in-stream capture gate executing in `O(channels * frames)`.
///
/// Design:
/// - Control-plane writers publish configuration & flags via C11 atomics (`storeRelease`).
/// - The single real-time capture thread owns the VAD hysteresis FSM scalars exclusively
///   (zero locks, zero CAS retry loops, zero heap allocations, zero Swift ARC/ObjC traffic).
/// - Closed/muted/deafened frames are zeroed in place while preserving hot-mic capture state.
/// - Non-finite samples (`NaN`, `±Infinity`) are sanitized fail-safe to `0.0`.
public final class MumboInStreamAudioGate: @unchecked Sendable {
    private static let vadStateSilent: UInt32 = 0
    private static let vadStateAttacking: UInt32 = 1
    private static let vadStateSpeaking: UInt32 = 2
    private static let vadStateHold: UInt32 = 3

    // Control-plane -> RT thread atomics.
    private let modeRaw: MumboAtomicU32
    private let selfMuted = MumboAtomicU32(0)
    private let deafened = MumboAtomicU32(0)
    private let pttActive = MumboAtomicU32(0)
    private let inputGainBits = MumboAtomicU32(Float(1.0).bitPattern)
    private let lowerThresholdBits: MumboAtomicU32
    private let upperThresholdBits: MumboAtomicU32
    private let holdDurationMs: MumboAtomicU32
    private let minAttackFrames: MumboAtomicU32
    private let blankingDurationMs: MumboAtomicU32
    private let postVADAGCEnabled: MumboAtomicU32
    private let configGeneration = MumboAtomicU64(1)

    // RT thread -> Control-plane telemetry atomics.
    private let rawInputRMSBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let rawInputPeakBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let preMuteInputRMSBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let preMuteInputPeakBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let outputRMSBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let outputPeakBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let isGateOpenAtomic = MumboAtomicU32(0)
    private let closedSinceUptimeNs = MumboAtomicU64(0)
    private let agcEnvelopeRMSBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let agcGainBits = MumboAtomicU32(Float(1.0).bitPattern)
    private let agcActiveAtomic = MumboAtomicU32(0)

    public let postVADAGCConfig: MumboPostVADAGCConfig

    // RT-thread-exclusive VAD hysteresis, blanking & post-VAD AGC state (never touched outside processInPlace).
    private var rtLastGeneration: UInt64 = 0
    private var rtVADState: UInt32 = 0
    private var rtAttackFrames: UInt32 = 0
    private var rtHoldElapsedFrames: UInt64 = 0
    private var rtBlankingFramesLeft: UInt64 = 0
    private var rtWasOpen: Bool = false
    private var rtAGCInitialized: Bool = false
    private var rtAGCEnvelopeRMS: Float = 0.0
    private var rtAGCCurrentGain: Float = 1.0
    private var rtAGCWasEnabled: Bool = false

    public init(
        mode: MumboInStreamTransmitMode = .vad,
        vadConfiguration: MumboVADConfiguration = .default,
        blankingSeconds: TimeInterval = MumboHardwareMutePolicy.defaultModeSwitchBlankingSeconds,
        postVADAGCEnabled: Bool = false,
        postVADAGCConfig: MumboPostVADAGCConfig = .default
    ) {
        let clamped = vadConfiguration.clampedForInStreamGating()
        self.modeRaw = MumboAtomicU32(mode.rawValue)
        self.lowerThresholdBits = MumboAtomicU32(clamped.lowerThreshold.bitPattern)
        self.upperThresholdBits = MumboAtomicU32(clamped.upperThreshold.bitPattern)
        self.holdDurationMs = MumboAtomicU32(Self.secondsToClampedMs(clamped.holdDurationSeconds, maxMs: 300))
        self.minAttackFrames = MumboAtomicU32(UInt32(max(1, clamped.minAttackSamples)))
        self.blankingDurationMs = MumboAtomicU32(Self.secondsToClampedMs(blankingSeconds, maxMs: 1_000))
        self.postVADAGCEnabled = MumboAtomicU32(postVADAGCEnabled ? 1 : 0)
        self.postVADAGCConfig = postVADAGCConfig
    }

    /// Enables or disables the lock-free post-VAD AGC stage (speech-only averaging).
    public func setPostVADAGCEnabled(_ enabled: Bool) {
        postVADAGCEnabled.storeRelease(enabled ? 1 : 0)
    }

    /// Whether the post-VAD AGC stage is currently enabled.
    public var isPostVADAGCEnabled: Bool {
        postVADAGCEnabled.loadRelaxed() != 0
    }

    public func setMode(_ mode: MumboInStreamTransmitMode, blankingSeconds: TimeInterval? = nil) {
        if let blankingSeconds {
            blankingDurationMs.storeRelaxed(Self.secondsToClampedMs(blankingSeconds, maxMs: 1_000))
        }
        let previous = modeRaw.loadRelaxed()
        guard previous != mode.rawValue else { return }
        modeRaw.storeRelease(mode.rawValue)
        if mode != .ptt {
            pttActive.storeRelease(0)
        }
        bumpGeneration()
    }

    public func setSelfMuted(_ muted: Bool) {
        selfMuted.storeRelease(muted ? 1 : 0)
        if muted {
            pttActive.storeRelease(0)
        }
    }

    public func setDeafened(_ isDeafened: Bool) {
        deafened.storeRelease(isDeafened ? 1 : 0)
        if isDeafened {
            selfMuted.storeRelease(1)
            pttActive.storeRelease(0)
        }
    }

    public func setPTTActive(_ active: Bool) {
        pttActive.storeRelease(active ? 1 : 0)
    }

    /// Wait-free, lock-free check indicating whether the pre-fader sidechain key should be suppressed
    /// (self-muted, deafened, or in PTT mode while PTT is released).
    public var isSidechainKeySuppressed: Bool {
        if selfMuted.loadAcquire() != 0 || deafened.loadAcquire() != 0 {
            return true
        }
        if modeRaw.loadAcquire() == MumboInStreamTransmitMode.ptt.rawValue {
            return pttActive.loadAcquire() == 0
        }
        return false
    }

    /// Sets the `0–200%` input microphone gain (`0.0...2.0`), applied with soft-knee limiting.
    public func setInputGain(_ gain: Float) {
        let clamped = MumboMicGainLimiter.sanitizeGain(gain)
        inputGainBits.storeRelease(clamped.bitPattern)
    }

    /// Current sanitized input microphone gain (`0.0...2.0`).
    public var inputGain: Float {
        MumboMicGainLimiter.sanitizeGain(Float(bitPattern: inputGainBits.loadRelaxed()))
    }

    public func updateVADConfiguration(_ configuration: MumboVADConfiguration) {
        let clamped = configuration.clampedForInStreamGating()
        lowerThresholdBits.storeRelaxed(clamped.lowerThreshold.bitPattern)
        upperThresholdBits.storeRelaxed(clamped.upperThreshold.bitPattern)
        holdDurationMs.storeRelaxed(Self.secondsToClampedMs(clamped.holdDurationSeconds, maxMs: 300))
        minAttackFrames.storeRelease(UInt32(max(1, clamped.minAttackSamples)))
    }

    public func meterSnapshot() -> MumboAudioGateMeterSnapshot {
        let rawRMS = Float(bitPattern: rawInputRMSBits.loadRelaxed())
        let rawPeak = Float(bitPattern: rawInputPeakBits.loadRelaxed())
        let preMuteRMS = Float(bitPattern: preMuteInputRMSBits.loadRelaxed())
        let preMutePeak = Float(bitPattern: preMuteInputPeakBits.loadRelaxed())
        let outRMS = Float(bitPattern: outputRMSBits.loadRelaxed())
        let outPeak = Float(bitPattern: outputPeakBits.loadRelaxed())
        let open = isGateOpenAtomic.loadAcquire() != 0
        let closedAt = closedSinceUptimeNs.loadRelaxed()
        let agcEnv = Float(bitPattern: agcEnvelopeRMSBits.loadRelaxed())
        let agcGain = Float(bitPattern: agcGainBits.loadRelaxed())
        let agcActive = agcActiveAtomic.loadRelaxed() != 0
        return MumboAudioGateMeterSnapshot(
            rawInputRMS: rawRMS.isFinite ? rawRMS : 0.0,
            rawInputPeak: rawPeak.isFinite ? rawPeak : 0.0,
            preMuteInputRMS: preMuteRMS.isFinite ? preMuteRMS : 0.0,
            preMuteInputPeak: preMutePeak.isFinite ? preMutePeak : 0.0,
            outputRMS: outRMS.isFinite ? outRMS : 0.0,
            outputPeak: outPeak.isFinite ? outPeak : 0.0,
            isGateOpen: open,
            closedSinceUptimeNs: closedAt,
            agcEnvelopeRMS: agcEnv.isFinite ? agcEnv : 0.0,
            agcGain: agcGain.isFinite ? agcGain : 1.0,
            isAGCActive: agcActive
        )
    }

    /// Evaluates whether prolonged closed-gate silence exceeds the configured hardware-mute policy.
    public func shouldHardwareMuteForProlongedSilence(
        policy: MumboHardwareMutePolicy,
        nowUptimeNs: UInt64 = mumboMonotonicNowNs()
    ) -> Bool {
        guard let idleSeconds = policy.idleHardwareMuteAfterSeconds, idleSeconds > 0 else {
            return false
        }
        guard isGateOpenAtomic.loadAcquire() == 0 else {
            return false
        }
        let closedAt = closedSinceUptimeNs.loadRelaxed()
        guard closedAt > 0 else { return false }
        return mumboElapsedNs(from: closedAt, to: nowUptimeNs) >= mumboSecondsToNs(idleSeconds)
    }

    /// Processes non-interleaved Float32 channel buffers in place on the real-time audio thread.
    /// Zero locks, zero heap allocations, zero Objective-C message sends, `O(channels * frames)`.
    ///
    /// - Parameters:
    ///   - channels: Pointer to per-channel mutable Float32 buffers.
    ///   - channelCount: Number of valid channels.
    ///   - frameCount: Number of frames per channel.
    ///   - sampleRateHz: Stream sample rate in Hz.
    ///   - sampleScale: Multiplier converting raw sample values to normalized `[-1.0, 1.0]`
    ///     (use `1.0 / 32_768.0` for LiveKit's Int16-scaled Float32 buffers).
    /// - Returns: `true` if audio passed through open gate; `false` if zeroed in place.
    @discardableResult
    public func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleRateHz: Int,
        sampleScale: Float = 1.0
    ) -> Bool {
        guard channelCount > 0, frameCount > 0 else {
            return false
        }

        let safeRate = UInt64(max(1, sampleRateHz))
        let safeScale: Float = (sampleScale.isFinite && sampleScale > 0) ? sampleScale : 0.0
        let frameCountU64 = UInt64(frameCount)
        let rawGain = Float(bitPattern: inputGainBits.loadAcquire())
        let safeGain: Float = rawGain.isFinite ? min(max(MumboMicGainLimiter.minGain, rawGain), MumboMicGainLimiter.maxGain) : 0.0
        let invScale: Float = safeScale > 0 ? (1.0 / safeScale) : 0.0

        // Detect mode switch generation bump and start brief blanking window to prevent jumps.
        let currentGen = configGeneration.loadAcquire()
        if currentGen != rtLastGeneration {
            let isFirstCallback = (rtLastGeneration == 0)
            rtLastGeneration = currentGen
            rtVADState = Self.vadStateSilent
            rtAttackFrames = 0
            rtHoldElapsedFrames = 0
            if !isFirstCallback {
                let blankMs = UInt64(blankingDurationMs.loadRelaxed())
                rtBlankingFramesLeft = (safeRate * blankMs) / 1_000
            } else {
                rtBlankingFramesLeft = 0
            }
        }

        // Single-pass gain + soft-limiter, NaN/±Infinity sanitization, and level computation.
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        let needsGainOrLimit = (safeGain != 1.0)
        for ch in 0..<channelCount {
            let buf = channels[ch]
            for i in 0..<frameCount {
                let raw = buf[i]
                if !raw.isFinite {
                    buf[i] = 0.0
                    continue
                }
                let normalized = raw * safeScale
                let limited = MumboMicGainLimiter.apply(normalizedSample: normalized, gain: safeGain)
                if needsGainOrLimit || abs(normalized) > MumboMicGainLimiter.knee {
                    let outSample = limited * invScale
                    buf[i] = outSample.isFinite ? outSample : 0.0
                }
                let absVal = abs(limited)
                if absVal > peak { peak = absVal }
                sumSquares += Double(limited * limited)
            }
        }
        let totalSamples = Double(channelCount * frameCount)
        let rms = Float((sumSquares / totalSamples).squareRoot())
        let safeRMS = rms.isFinite ? rms : 0.0
        let safePeak = peak.isFinite ? peak : 0.0

        // Always record pre-mute local input monitor levels before gating/zeroing outgoing PCM.
        // Strictly local UI metering; never transmitted over LiveKit or control plane.
        preMuteInputRMSBits.storeRelaxed(safeRMS.bitPattern)
        preMuteInputPeakBits.storeRelaxed(safePeak.bitPattern)

        let mutedFlag = selfMuted.loadAcquire() != 0
        let deafenedFlag = deafened.loadAcquire() != 0

        if mutedFlag || deafenedFlag {
            rawInputRMSBits.storeRelaxed(Float(0.0).bitPattern)
            rawInputPeakBits.storeRelaxed(Float(0.0).bitPattern)
        } else {
            rawInputRMSBits.storeRelaxed(safeRMS.bitPattern)
            rawInputPeakBits.storeRelaxed(safePeak.bitPattern)
        }

        // Determine gate open/closed without blocking or allocation.
        var gateOpen = false
        if !mutedFlag && !deafenedFlag {
            if rtBlankingFramesLeft > 0 {
                if rtBlankingFramesLeft > frameCountU64 {
                    rtBlankingFramesLeft -= frameCountU64
                } else {
                    rtBlankingFramesLeft = 0
                }
                gateOpen = false
            } else {
                let mode = modeRaw.loadAcquire()
                if mode == MumboInStreamTransmitMode.continuous.rawValue {
                    gateOpen = true
                } else if mode == MumboInStreamTransmitMode.ptt.rawValue {
                    gateOpen = pttActive.loadAcquire() != 0
                } else {
                    let lower = Float(bitPattern: lowerThresholdBits.loadRelaxed())
                    let upper = Float(bitPattern: upperThresholdBits.loadRelaxed())
                    let holdMs = UInt64(holdDurationMs.loadRelaxed())
                    let holdLimitFrames = (safeRate * holdMs) / 1_000
                    let attackNeeded = max(1, minAttackFrames.loadAcquire())
                    let meterLevel = MumboAudioDSPHelpers.displayMeterLevel(rms: safeRMS, peak: safePeak)
                    gateOpen = stepVADLockedFree(
                        level: meterLevel,
                        lower: lower,
                        upper: upper,
                        holdLimitFrames: holdLimitFrames,
                        attackNeeded: attackNeeded,
                        frameCount: frameCountU64
                    )
                }
            }
        } else {
            rtVADState = Self.vadStateSilent
            rtAttackFrames = 0
            rtHoldElapsedFrames = 0
        }

        let agcEnabled = postVADAGCEnabled.loadAcquire() != 0
        if !agcEnabled && rtAGCWasEnabled {
            rtAGCInitialized = false
            rtAGCEnvelopeRMS = 0.0
            rtAGCCurrentGain = 1.0
            rtAGCWasEnabled = false
            agcEnvelopeRMSBits.storeRelaxed(Float(0.0).bitPattern)
            agcGainBits.storeRelaxed(Float(1.0).bitPattern)
            agcActiveAtomic.storeRelaxed(0)
        }

        if gateOpen {
            var outRMS = safeRMS
            var outPeak = safePeak
            if agcEnabled {
                rtAGCWasEnabled = true
                // Speech-only averaging: update RMS envelope and gain strictly while gate is open
                // and frame energy is above floor; non-speech / silent frames never pump gain.
                if safeRMS.isFinite && safeRMS > MumboPostVADAGCConfig.minSpeechRMS {
                    let cfg = postVADAGCConfig
                    let dt = Float(frameCountU64) / Float(safeRate)
                    if !rtAGCInitialized {
                        rtAGCEnvelopeRMS = safeRMS
                        rtAGCInitialized = true
                    } else {
                        let envAlpha = dt / (cfg.envelopeTimeSeconds + dt)
                        let nextEnv = rtAGCEnvelopeRMS + envAlpha * (safeRMS - rtAGCEnvelopeRMS)
                        rtAGCEnvelopeRMS = (nextEnv.isFinite && nextEnv > 0.0) ? nextEnv : safeRMS
                    }
                    let desiredRaw = cfg.targetRMS / rtAGCEnvelopeRMS
                    let desiredGain = desiredRaw.isFinite
                        ? min(max(cfg.minGain, desiredRaw), cfg.maxGain)
                        : 1.0
                    let tau = desiredGain < rtAGCCurrentGain ? cfg.attackTimeSeconds : cfg.releaseTimeSeconds
                    let gainAlpha = dt / (tau + dt)
                    let nextGain = rtAGCCurrentGain + gainAlpha * (desiredGain - rtAGCCurrentGain)
                    rtAGCCurrentGain = nextGain.isFinite
                        ? min(max(cfg.minGain, nextGain), cfg.maxGain)
                        : 1.0
                }

                let activeGain = rtAGCCurrentGain.isFinite
                    ? min(max(postVADAGCConfig.minGain, rtAGCCurrentGain), postVADAGCConfig.maxGain)
                    : 1.0
                var postSumSquares: Double = 0.0
                var postPeak: Float = 0.0
                for ch in 0..<channelCount {
                    let buf = channels[ch]
                    for i in 0..<frameCount {
                        let sample = buf[i]
                        if !sample.isFinite {
                            buf[i] = 0.0
                            continue
                        }
                        let normalized = sample * safeScale
                        let limited = MumboMicGainLimiter.softLimit(normalized * activeGain)
                        let outSample = limited * invScale
                        buf[i] = outSample.isFinite ? outSample : 0.0
                        let absVal = abs(limited)
                        if absVal > postPeak { postPeak = absVal }
                        postSumSquares += Double(limited * limited)
                    }
                }
                let computedOutRMS = Float((postSumSquares / totalSamples).squareRoot())
                outRMS = computedOutRMS.isFinite ? computedOutRMS : 0.0
                outPeak = postPeak.isFinite ? postPeak : 0.0
                agcEnvelopeRMSBits.storeRelaxed(rtAGCEnvelopeRMS.bitPattern)
                agcGainBits.storeRelaxed(activeGain.bitPattern)
                agcActiveAtomic.storeRelaxed(1)
            } else {
                agcActiveAtomic.storeRelaxed(0)
            }

            outputRMSBits.storeRelaxed(outRMS.bitPattern)
            outputPeakBits.storeRelaxed(outPeak.bitPattern)
            isGateOpenAtomic.storeRelease(1)
            rtWasOpen = true
            return true
        }

        // Closed gate: zero every channel buffer in place while keeping capture track hot.
        // Post-VAD AGC envelope and gain remain completely frozen across silence/mute/deafen.
        for ch in 0..<channelCount {
            let buf = channels[ch]
            for i in 0..<frameCount {
                buf[i] = 0.0
            }
        }
        if agcEnabled {
            agcEnvelopeRMSBits.storeRelaxed(rtAGCEnvelopeRMS.bitPattern)
            agcGainBits.storeRelaxed(rtAGCCurrentGain.bitPattern)
        }
        agcActiveAtomic.storeRelaxed(0)
        outputRMSBits.storeRelaxed(Float(0.0).bitPattern)
        outputPeakBits.storeRelaxed(Float(0.0).bitPattern)
        isGateOpenAtomic.storeRelease(0)
        if rtWasOpen || closedSinceUptimeNs.loadRelaxed() == 0 {
            closedSinceUptimeNs.storeRelaxed(mumboMonotonicNowNs())
        }
        rtWasOpen = false
        return false
    }

    @inline(__always)
    private func stepVADLockedFree(
        level: Float,
        lower: Float,
        upper: Float,
        holdLimitFrames: UInt64,
        attackNeeded: UInt32,
        frameCount: UInt64
    ) -> Bool {
        switch rtVADState {
        case Self.vadStateSilent:
            if level >= upper {
                if attackNeeded <= 1 {
                    rtVADState = Self.vadStateSpeaking
                    rtAttackFrames = 0
                    rtHoldElapsedFrames = 0
                    return true
                }
                rtVADState = Self.vadStateAttacking
                rtAttackFrames = 1
            }
            return false

        case Self.vadStateAttacking:
            if level >= upper {
                rtAttackFrames &+= 1
                if rtAttackFrames >= attackNeeded {
                    rtVADState = Self.vadStateSpeaking
                    rtAttackFrames = 0
                    rtHoldElapsedFrames = 0
                    return true
                }
            } else {
                rtVADState = Self.vadStateSilent
                rtAttackFrames = 0
            }
            return false

        case Self.vadStateSpeaking:
            if level > lower {
                return true
            }
            if holdLimitFrames == 0 || frameCount >= holdLimitFrames {
                rtVADState = Self.vadStateSilent
                rtHoldElapsedFrames = 0
                return false
            }
            rtVADState = Self.vadStateHold
            rtHoldElapsedFrames = frameCount
            return true

        default: // Self.vadStateHold
            if level > lower {
                rtVADState = Self.vadStateSpeaking
                rtHoldElapsedFrames = 0
                return true
            }
            let (nextElapsed, overflow) = rtHoldElapsedFrames.addingReportingOverflow(frameCount)
            if overflow || nextElapsed >= holdLimitFrames {
                rtVADState = Self.vadStateSilent
                rtHoldElapsedFrames = 0
                return false
            }
            rtHoldElapsedFrames = nextElapsed
            return true
        }
    }

    private func bumpGeneration() {
        let next = configGeneration.loadRelaxed() &+ 1
        configGeneration.storeRelease(next == 0 ? 1 : next)
    }

    private static func secondsToClampedMs(_ seconds: TimeInterval, maxMs: UInt32) -> UInt32 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let ms = (seconds * 1_000.0).rounded()
        if ms >= Double(maxMs) { return maxMs }
        return UInt32(max(0.0, ms))
    }
}

// MARK: - 4-Whitelist Audio Ownership & Serial Handoff Coordinator

/// The only 4 scenarios permitted to hold microphone ownership.
public enum MumboAudioOwnershipLease: String, CaseIterable, Codable, Hashable, Sendable {
    case vadOnboarding = "vad_onboarding"
    case inputSettings = "input_settings"
    case audioMixer = "audio_mixer"
    case activeCall = "active_call"
}

/// Effective hardware session mode arbitrated from active leases and preserve tokens.
public enum MumboAudioSessionCategoryMode: String, Equatable, Sendable {
    /// No active leases: iOS switches to `.ambient` / `.default` and deactivates without interrupting music.
    case idleAmbient = "idle_ambient"
    /// Local mic preview / settings / VAD onboarding / mixer without LiveKit owning capture.
    case localMonitor = "local_monitor"
    /// LiveKit `AudioManager` owns capture/playout exclusively.
    case activeVoiceCall = "active_voice_call"
}

public enum MumboAudioPermissionStatus: String, Equatable, Sendable {
    case granted
    case denied
    case restricted
    case undetermined
}

public enum MumboAudioSessionError: LocalizedError, Equatable, Sendable {
    case microphonePermissionDenied
    case microphonePermissionRestricted
    case invalidPreserveToken
    case preserveTokenExpired
    case driverFailure(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission is denied."
        case .microphonePermissionRestricted:
            return "Microphone access is restricted by system policy."
        case .invalidPreserveToken:
            return "Audio preserve handoff token is invalid."
        case .preserveTokenExpired:
            return "Audio preserve handoff token expired."
        case let .driverFailure(message):
            return "Audio session transition failed: \(message)"
        }
    }
}

/// Token keeping local microphone active across a transient sheet transition
/// (e.g., `inputSettings` -> `vadOnboarding`) without stop/start glitching.
public struct MumboAudioPreserveToken: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let fromLease: MumboAudioOwnershipLease
    public let toLease: MumboAudioOwnershipLease
    public let expiresAtUptimeNs: UInt64

    public init(
        id: UUID = UUID(),
        fromLease: MumboAudioOwnershipLease,
        toLease: MumboAudioOwnershipLease,
        expiresAtUptimeNs: UInt64
    ) {
        self.id = id
        self.fromLease = fromLease
        self.toLease = toLease
        self.expiresAtUptimeNs = expiresAtUptimeNs
    }
}

/// Recorded transition emitted by `MumboAudioOwnershipState`.
public enum MumboAudioSessionAction: Equatable, Sendable {
    case startLocalMonitor
    case stopLocalMonitor
    case enterActiveCall
    case leaveActiveCall
    case deactivateToAmbient
}

/// Pure deterministic state machine for 4-whitelist lazy mic activation,
/// preserve-token handoff, timeout auto-release, and serial local->LiveKit ownership transfer.
public struct MumboAudioOwnershipState: Equatable, Sendable {
    public private(set) var activeLeases: Set<MumboAudioOwnershipLease> = []
    public private(set) var preserveTokens: [UUID: MumboAudioPreserveToken] = [:]
    public private(set) var mode: MumboAudioSessionCategoryMode = .idleAmbient

    public init() {}

    public var isMicrophoneActive: Bool {
        mode != .idleAmbient
    }

    public mutating func acquire(
        _ lease: MumboAudioOwnershipLease,
        preserveToken: MumboAudioPreserveToken? = nil,
        nowUptimeNs: UInt64
    ) throws -> [MumboAudioSessionAction] {
        var actions = sweepExpiredTokens(nowUptimeNs: nowUptimeNs)

        if let token = preserveToken {
            guard let stored = preserveTokens[token.id],
                  stored.toLease == lease else {
                throw MumboAudioSessionError.invalidPreserveToken
            }
            preserveTokens.removeValue(forKey: token.id)
            if nowUptimeNs >= stored.expiresAtUptimeNs {
                actions.append(contentsOf: reconcileMode())
                throw MumboAudioSessionError.preserveTokenExpired
            }
        }

        activeLeases.insert(lease)
        actions.append(contentsOf: reconcileMode())
        return actions
    }

    @discardableResult
    public mutating func release(
        _ lease: MumboAudioOwnershipLease,
        nowUptimeNs: UInt64
    ) -> [MumboAudioSessionAction] {
        var actions = sweepExpiredTokens(nowUptimeNs: nowUptimeNs)
        activeLeases.remove(lease)
        actions.append(contentsOf: reconcileMode())
        return actions
    }

    public mutating func beginPreserveHandoff(
        from: MumboAudioOwnershipLease,
        to: MumboAudioOwnershipLease,
        timeoutSeconds: TimeInterval,
        nowUptimeNs: UInt64,
        tokenID: UUID = UUID()
    ) -> MumboAudioPreserveToken {
        let clampedTimeout = timeoutSeconds.isFinite && timeoutSeconds > 0
            ? min(timeoutSeconds, 30.0)
            : 5.0
        let expiresAt = mumboSaturatingAddNs(nowUptimeNs, mumboSecondsToNs(clampedTimeout))
        let token = MumboAudioPreserveToken(
            id: tokenID,
            fromLease: from,
            toLease: to,
            expiresAtUptimeNs: expiresAt
        )
        preserveTokens[token.id] = token
        return token
    }

    @discardableResult
    public mutating func cancelPreserveHandoff(
        _ token: MumboAudioPreserveToken,
        nowUptimeNs: UInt64
    ) -> [MumboAudioSessionAction] {
        var actions = sweepExpiredTokens(nowUptimeNs: nowUptimeNs)
        preserveTokens.removeValue(forKey: token.id)
        actions.append(contentsOf: reconcileMode())
        return actions
    }

    @discardableResult
    public mutating func sweepExpiredTokens(nowUptimeNs: UInt64) -> [MumboAudioSessionAction] {
        let expiredIDs = preserveTokens.compactMap { id, token in
            nowUptimeNs >= token.expiresAtUptimeNs ? id : nil
        }
        guard !expiredIDs.isEmpty else { return [] }
        for id in expiredIDs {
            preserveTokens.removeValue(forKey: id)
        }
        return reconcileMode()
    }

    private mutating func reconcileMode() -> [MumboAudioSessionAction] {
        let target: MumboAudioSessionCategoryMode
        if activeLeases.contains(.activeCall) {
            target = .activeVoiceCall
        } else if !activeLeases.isEmpty || !preserveTokens.isEmpty {
            target = .localMonitor
        } else {
            target = .idleAmbient
        }

        guard target != mode else { return [] }
        let previous = mode
        mode = target

        switch (previous, target) {
        case (.idleAmbient, .localMonitor):
            return [.startLocalMonitor]
        case (.localMonitor, .idleAmbient):
            return [.stopLocalMonitor, .deactivateToAmbient]
        case (.localMonitor, .activeVoiceCall):
            // Serial ownership transfer: always reclaim local monitor BEFORE LiveKit takes over.
            return [.stopLocalMonitor, .enterActiveCall]
        case (.idleAmbient, .activeVoiceCall):
            return [.enterActiveCall]
        case (.activeVoiceCall, .localMonitor):
            return [.leaveActiveCall, .startLocalMonitor]
        case (.activeVoiceCall, .idleAmbient):
            return [.leaveActiveCall, .deactivateToAmbient]
        default:
            return []
        }
    }
}

/// Platform driver boundary executed serially by `MumboAudioSessionCoordinator`.
public protocol MumboAudioSessionDriver: AnyObject, Sendable {
    func startLocalMonitor() throws
    func stopLocalMonitor()
    func enterActiveCallMode() throws
    func leaveActiveCallMode()
    func deactivateToAmbient()
    func currentPermissionStatus() -> MumboAudioPermissionStatus
    func requestMicrophonePermission() async -> Bool
}

public extension MumboAudioSessionDriver {
    func currentPermissionStatus() -> MumboAudioPermissionStatus { .granted }
    func requestMicrophonePermission() async -> Bool { currentPermissionStatus() == .granted }
}

/// Default offline driver used by `MumboCore` tests and previews.
public final class NoOpAudioSessionDriver: MumboAudioSessionDriver, @unchecked Sendable {
    public init() {}
    public func startLocalMonitor() throws {}
    public func stopLocalMonitor() {}
    public func enterActiveCallMode() throws {}
    public func leaveActiveCallMode() {}
    public func deactivateToAmbient() {}
}

/// Serial-queue arbiter enforcing the 4-whitelist microphone rule, preserve-token handoffs,
/// automatic timeout release, and fast-fail microphone permission checks.
public final class MumboAudioSessionCoordinator: @unchecked Sendable {
    public static let defaultPreserveTimeoutSeconds: TimeInterval = 5.0

    private let queue = DispatchQueue(label: "mumbo.audio.session.coordinator")
    private let driver: any MumboAudioSessionDriver
    private let clock: @Sendable () -> UInt64
    private var state = MumboAudioOwnershipState()
    private var expiryWorkItems: [UUID: DispatchWorkItem] = [:]
    private var modeChangeHandler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?

    public init(
        driver: any MumboAudioSessionDriver = NoOpAudioSessionDriver(),
        clock: @escaping @Sendable () -> UInt64 = { mumboMonotonicNowNs() }
    ) {
        self.driver = driver
        self.clock = clock
    }

    public func setModeChangeHandler(_ handler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?) {
        queue.sync {
            modeChangeHandler = handler
        }
    }

    public var currentMode: MumboAudioSessionCategoryMode {
        queue.sync { state.mode }
    }

    public var activeLeases: Set<MumboAudioOwnershipLease> {
        queue.sync { state.activeLeases }
    }

    public var isMicrophoneActive: Bool {
        queue.sync { state.isMicrophoneActive }
    }

    public var currentPermissionStatus: MumboAudioPermissionStatus {
        driver.currentPermissionStatus()
    }

    /// Acquires a lease synchronously after fast-failing on denied/restricted permissions.
    /// Set `skipPermissionCheck: true` for listen-only/deafened call joins that do not capture mic audio.
    public func acquire(
        _ lease: MumboAudioOwnershipLease,
        preserveToken: MumboAudioPreserveToken? = nil,
        skipPermissionCheck: Bool = false
    ) throws {
        if !skipPermissionCheck {
            let permission = driver.currentPermissionStatus()
            switch permission {
            case .denied:
                throw MumboAudioSessionError.microphonePermissionDenied
            case .restricted:
                throw MumboAudioSessionError.microphonePermissionRestricted
            case .granted, .undetermined:
                break
            }
        }

        let notification: (mode: MumboAudioSessionCategoryMode, handler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?)? = try queue.sync {
            let previousState = state
            let actions = try state.acquire(lease, preserveToken: preserveToken, nowUptimeNs: clock())
            do {
                let changedMode = try executeActionsLocked(actions, previousMode: previousState.mode)
                // Only cancel the preserve token's expiry timer AFTER the driver transition succeeds,
                // so a thrown error leaves the restored token's auto-release timer intact.
                if let token = preserveToken {
                    cancelExpiryLocked(for: token.id)
                }
                guard let changedMode, let handler = modeChangeHandler else { return nil }
                return (changedMode, handler)
            } catch {
                // Compensate multi-step transitions before restoring state so hardware & state stay aligned.
                let compensatedMode = compensateFailureLocked(from: previousState.mode, failedDuring: actions)
                if compensatedMode == previousState.mode {
                    state = previousState
                } else {
                    state = MumboAudioOwnershipState()
                }
                throw error
            }
        }
        // Always invoke modeChangeHandler strictly outside queue.sync to prevent re-entrancy deadlocks.
        if let notification {
            notification.handler?(notification.mode)
        }
    }

    /// Acquires a lease after explicitly resolving microphone permission without hanging on denials.
    public func acquireWithPermissionCheck(
        _ lease: MumboAudioOwnershipLease,
        preserveToken: MumboAudioPreserveToken? = nil
    ) async throws {
        let status = driver.currentPermissionStatus()
        switch status {
        case .denied:
            throw MumboAudioSessionError.microphonePermissionDenied
        case .restricted:
            throw MumboAudioSessionError.microphonePermissionRestricted
        case .undetermined:
            let granted = await driver.requestMicrophonePermission()
            guard granted else {
                throw MumboAudioSessionError.microphonePermissionDenied
            }
        case .granted:
            break
        }
        try acquire(lease, preserveToken: preserveToken)
    }

    public func release(_ lease: MumboAudioOwnershipLease) {
        let notification: (mode: MumboAudioSessionCategoryMode, handler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?)? = queue.sync {
            let previousMode = state.mode
            let actions = state.release(lease, nowUptimeNs: clock())
            guard let changedMode = try? executeActionsLocked(actions, previousMode: previousMode),
                  let handler = modeChangeHandler else {
                return nil
            }
            return (changedMode, handler)
        }
        if let notification {
            notification.handler?(notification.mode)
        }
    }

    public func beginPreserveHandoff(
        from: MumboAudioOwnershipLease,
        to: MumboAudioOwnershipLease,
        timeoutSeconds: TimeInterval = defaultPreserveTimeoutSeconds
    ) -> MumboAudioPreserveToken {
        queue.sync {
            let now = clock()
            let token = state.beginPreserveHandoff(
                from: from,
                to: to,
                timeoutSeconds: timeoutSeconds,
                nowUptimeNs: now
            )
            let clampedDelay = timeoutSeconds.isFinite && timeoutSeconds > 0
                ? min(timeoutSeconds, 30.0)
                : Self.defaultPreserveTimeoutSeconds
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.expiryWorkItems.removeValue(forKey: token.id)
                let previousMode = self.state.mode
                let actions = self.state.sweepExpiredTokens(nowUptimeNs: self.clock())
                guard let changedMode = try? self.executeActionsLocked(actions, previousMode: previousMode),
                      let handler = self.modeChangeHandler else {
                    return
                }
                // Dispatch off the serial queue so handler callbacks can re-enter coordinator safely.
                DispatchQueue.global(qos: .utility).async {
                    handler(changedMode)
                }
            }
            expiryWorkItems[token.id] = item
            queue.asyncAfter(deadline: .now() + clampedDelay, execute: item)
            return token
        }
    }

    public func cancelPreserveHandoff(_ token: MumboAudioPreserveToken) {
        let notification: (mode: MumboAudioSessionCategoryMode, handler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?)? = queue.sync {
            cancelExpiryLocked(for: token.id)
            let previousMode = state.mode
            let actions = state.cancelPreserveHandoff(token, nowUptimeNs: clock())
            guard let changedMode = try? executeActionsLocked(actions, previousMode: previousMode),
                  let handler = modeChangeHandler else {
                return nil
            }
            return (changedMode, handler)
        }
        if let notification {
            notification.handler?(notification.mode)
        }
    }

    public func sweepExpiredPreserveTokens() {
        let notification: (mode: MumboAudioSessionCategoryMode, handler: (@Sendable (MumboAudioSessionCategoryMode) -> Void)?)? = queue.sync {
            let previousMode = state.mode
            let actions = state.sweepExpiredTokens(nowUptimeNs: clock())
            guard let changedMode = try? executeActionsLocked(actions, previousMode: previousMode),
                  let handler = modeChangeHandler else {
                return nil
            }
            return (changedMode, handler)
        }
        if let notification {
            notification.handler?(notification.mode)
        }
    }

    // MARK: - VAD Onboarding Wizard Handoff Helpers

    /// Begins a `5s` preserve-token handoff from `.inputSettings` to `.vadOnboarding`
    /// so the local microphone monitor stays warm without stop/start glitching.
    public func beginVADOnboardingHandoff(
        timeoutSeconds: TimeInterval = defaultPreserveTimeoutSeconds
    ) -> MumboAudioPreserveToken {
        beginPreserveHandoff(
            from: .inputSettings,
            to: .vadOnboarding,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Acquires `.vadOnboarding`, consuming an optional preserve token issued from `.inputSettings`.
    public func enterVADOnboarding(preserveToken: MumboAudioPreserveToken? = nil) throws {
        try acquire(.vadOnboarding, preserveToken: preserveToken)
    }

    /// Releases `.vadOnboarding` and cancels any unconsumed preserve token so the microphone
    /// cleanly deactivates to `.idleAmbient` when no other lease remains.
    public func exitVADOnboarding(unconsumedToken: MumboAudioPreserveToken? = nil) {
        if let token = unconsumedToken {
            cancelPreserveHandoff(token)
        }
        release(.vadOnboarding)
    }

    private func cancelExpiryLocked(for tokenID: UUID) {
        expiryWorkItems.removeValue(forKey: tokenID)?.cancel()
    }

    private func executeActionsLocked(
        _ actions: [MumboAudioSessionAction],
        previousMode: MumboAudioSessionCategoryMode
    ) throws -> MumboAudioSessionCategoryMode? {
        guard !actions.isEmpty else { return nil }
        for action in actions {
            switch action {
            case .startLocalMonitor:
                try driver.startLocalMonitor()
            case .stopLocalMonitor:
                driver.stopLocalMonitor()
            case .enterActiveCall:
                try driver.enterActiveCallMode()
            case .leaveActiveCall:
                driver.leaveActiveCallMode()
            case .deactivateToAmbient:
                driver.deactivateToAmbient()
            }
        }
        return state.mode != previousMode ? state.mode : nil
    }

    private func compensateFailureLocked(
        from previousMode: MumboAudioSessionCategoryMode,
        failedDuring actions: [MumboAudioSessionAction]
    ) -> MumboAudioSessionCategoryMode {
        // When transitioning localMonitor -> activeVoiceCall, stopLocalMonitor already ran
        // before enterActiveCallMode threw. Compensate by restarting local monitor; if that
        // also fails, degrade honestly to idleAmbient rather than claiming localMonitor.
        if previousMode == .localMonitor, actions == [.stopLocalMonitor, .enterActiveCall] {
            do {
                try driver.startLocalMonitor()
                return .localMonitor
            } catch {
                driver.deactivateToAmbient()
                return .idleAmbient
            }
        }
        return previousMode
    }
}

// MARK: - 5s Bidirectional Audio Callback Health Watchdog

public enum MumboAudioDirection: String, CaseIterable, Codable, Hashable, Sendable {
    case input
    case output
}

public struct MumboAudioCallbackHealthSnapshot: Equatable, Sendable {
    public let isMonitoring: Bool
    public let monitoringStartedUptimeNs: UInt64
    public let lastInputCallbackUptimeNs: UInt64
    public let lastOutputCallbackUptimeNs: UInt64

    public init(
        isMonitoring: Bool,
        monitoringStartedUptimeNs: UInt64,
        lastInputCallbackUptimeNs: UInt64,
        lastOutputCallbackUptimeNs: UInt64
    ) {
        self.isMonitoring = isMonitoring
        self.monitoringStartedUptimeNs = monitoringStartedUptimeNs
        self.lastInputCallbackUptimeNs = lastInputCallbackUptimeNs
        self.lastOutputCallbackUptimeNs = lastOutputCallbackUptimeNs
    }
}

// MARK: - 32-Bucket Lock-Free Logarithmic Callback Latency Histogram

/// Snapshot of audio callback latency statistics read off the real-time thread.
public struct MumboAudioLatencyHistogramSnapshot: Equatable, Sendable {
    public static let empty = MumboAudioLatencyHistogramSnapshot(
        sampleCount: 0,
        avgMicroseconds: 0.0,
        maxMicroseconds: 0.0,
        p95Microseconds: 0.0,
        p99Microseconds: 0.0,
        buckets: Array(repeating: 0, count: MumboAudioLatencyHistogram.bucketCount)
    )

    public let sampleCount: UInt64
    public let avgMicroseconds: Double
    public let maxMicroseconds: Double
    public let p95Microseconds: Double
    public let p99Microseconds: Double
    public let buckets: [UInt64]

    public init(
        sampleCount: UInt64,
        avgMicroseconds: Double,
        maxMicroseconds: Double,
        p95Microseconds: Double,
        p99Microseconds: Double,
        buckets: [UInt64]
    ) {
        self.sampleCount = sampleCount
        self.avgMicroseconds = avgMicroseconds
        self.maxMicroseconds = maxMicroseconds
        self.p95Microseconds = p95Microseconds
        self.p99Microseconds = p99Microseconds
        self.buckets = buckets
    }
}

/// 32-bucket lock-free logarithmic audio callback latency histogram.
///
/// Real-time callback path invariants:
/// - Samples `1/8` callbacks by default via atomic sequence counter (`(seq & 7) == 0`).
/// - Zero heap allocations, zero locks, zero Objective-C sends, `O(1)` bucket indexing via `CLZ`.
/// - Bucket layout (microseconds):
///   - `0`: `[0, 1)` us
///   - `b` (`1...30`): `[2^(b-1), 2^b)` us
///   - `31`: `[2^30, ∞)` us
public final class MumboAudioLatencyHistogram: @unchecked Sendable {
    public static let bucketCount = 32
    /// Default sampling stride mask (`0x7` => sample 1 in 8 callbacks).
    public static let defaultSampleMask: UInt64 = 0x7

    private let buckets: UnsafeMutablePointer<mumbo_atomic_u64_t>
    private let sampleCount = MumboAtomicU64(0)
    private let totalDurationNs = MumboAtomicU64(0)
    private let maxDurationNs = MumboAtomicU64(0)
    private let callbackSequence = MumboAtomicU64(0)
    private let sampleMask: UInt64

    public init(sampleMask: UInt64 = defaultSampleMask) {
        self.sampleMask = sampleMask
        buckets = .allocate(capacity: Self.bucketCount)
        for idx in 0..<Self.bucketCount {
            mumbo_atomic_u64_init(buckets.advanced(by: idx), 0)
        }
    }

    deinit {
        buckets.deallocate()
    }

    /// Maps a duration in microseconds to a logarithmic bucket index in `0..<32` in `O(1)`.
    @inline(__always)
    public static func bucketIndex(forMicroseconds us: UInt64) -> Int {
        if us == 0 { return 0 }
        let idx = 64 - us.leadingZeroBitCount
        return idx < bucketCount ? idx : (bucketCount - 1)
    }

    /// Returns the exclusive upper bound in microseconds for a bucket index (`0..<31`).
    /// For overflow bucket `31`, callers clamp to the observed maximum.
    @inline(__always)
    public static func bucketUpperBoundMicroseconds(for index: Int) -> Double {
        if index <= 0 { return 1.0 }
        if index >= bucketCount - 1 { return Double(UInt64(1) << 30) }
        return Double(UInt64(1) << index)
    }

    /// Advances the callback sequence counter and returns `true` for sampled callbacks (`1/8` by default).
    /// Lock-free, zero-allocation, zero-ObjC.
    @inline(__always)
    public func shouldSampleCallback() -> Bool {
        let seq = callbackSequence.fetchAddRelaxed(1)
        return (seq & sampleMask) == 0
    }

    /// Records a callback duration in nanoseconds unconditionally on the real-time thread.
    /// Lock-free, zero-allocation, zero-ObjC.
    @inline(__always)
    public func recordDurationNs(_ durationNs: UInt64) {
        let us = durationNs / 1_000
        let index = Self.bucketIndex(forMicroseconds: us)
        _ = mumbo_atomic_u64_fetch_add_relaxed(buckets.advanced(by: index), 1)
        sampleCount.fetchAddRelaxed(1)
        totalDurationNs.fetchAddRelaxed(durationNs)
        maxDurationNs.fetchMaxRelaxed(durationNs)
    }

    /// Convenience helper sampling `1/8` callbacks before recording.
    @inline(__always)
    @discardableResult
    public func recordSampleIfDue(durationNs: UInt64) -> Bool {
        guard shouldSampleCallback() else { return false }
        recordDurationNs(durationNs)
        return true
    }

    /// Resets all buckets and aggregates. Call off the real-time thread (e.g., session start/stop).
    public func reset() {
        for idx in 0..<Self.bucketCount {
            mumbo_atomic_u64_store_relaxed(buckets.advanced(by: idx), 0)
        }
        sampleCount.storeRelaxed(0)
        totalDurationNs.storeRelaxed(0)
        maxDurationNs.storeRelaxed(0)
        callbackSequence.storeRelaxed(0)
    }

    /// Reads a consistent off-thread snapshot computing `avg / max / P95 / P99` in microseconds.
    public func snapshot() -> MumboAudioLatencyHistogramSnapshot {
        var counts = [UInt64](repeating: 0, count: Self.bucketCount)
        var bucketSum: UInt64 = 0
        for idx in 0..<Self.bucketCount {
            let c = mumbo_atomic_u64_load_relaxed(buckets.advanced(by: idx))
            counts[idx] = c
            bucketSum = bucketSum &+ c
        }
        let recordedCount = sampleCount.loadRelaxed()
        let effectiveCount = bucketSum > 0 ? bucketSum : recordedCount
        guard effectiveCount > 0 else {
            return .empty
        }
        let totalNs = totalDurationNs.loadRelaxed()
        let maxNs = maxDurationNs.loadRelaxed()
        let avgUs = (Double(totalNs) / Double(max(1, recordedCount))) / 1_000.0
        let maxUs = Double(maxNs) / 1_000.0
        let p95Us = Self.percentile(0.95, counts: counts, total: effectiveCount, maxUs: maxUs)
        let p99Us = max(p95Us, Self.percentile(0.99, counts: counts, total: effectiveCount, maxUs: maxUs))
        return MumboAudioLatencyHistogramSnapshot(
            sampleCount: recordedCount,
            avgMicroseconds: avgUs.isFinite ? min(avgUs, maxUs) : 0.0,
            maxMicroseconds: maxUs.isFinite ? maxUs : 0.0,
            p95Microseconds: p95Us.isFinite ? p95Us : 0.0,
            p99Microseconds: p99Us.isFinite ? p99Us : 0.0,
            buckets: counts
        )
    }

    private static func percentile(
        _ q: Double,
        counts: [UInt64],
        total: UInt64,
        maxUs: Double
    ) -> Double {
        guard total > 0 else { return 0.0 }
        let targetRank = max(1, min(total, UInt64((Double(total) * q).rounded(.up))))
        var cumulative: UInt64 = 0
        for idx in 0..<counts.count {
            let count = counts[idx]
            if count == 0 { continue }
            cumulative = cumulative &+ count
            if cumulative >= targetRank {
                if idx == counts.count - 1 {
                    return maxUs
                }
                return min(maxUs, bucketUpperBoundMicroseconds(for: idx))
            }
        }
        return maxUs
    }
}

/// Lock-free, zero-allocation, zero-ObjC bidirectional audio callback timestamp & latency tracker.
/// Silent frames MUST still call `recordInputCallback()` / `recordOutputCallback()` so silence
/// is never mistaken for a stalled audio callback.
public final class MumboAudioCallbackHealthTracker: @unchecked Sendable {
    private let isMonitoringFlag = MumboAtomicU32(0)
    private let monitoringStartedNs = MumboAtomicU64(0)
    private let lastInputNs = MumboAtomicU64(0)
    private let lastOutputNs = MumboAtomicU64(0)
    public let inputLatencyHistogram: MumboAudioLatencyHistogram
    public let outputLatencyHistogram: MumboAudioLatencyHistogram

    public init(sampleMask: UInt64 = MumboAudioLatencyHistogram.defaultSampleMask) {
        self.inputLatencyHistogram = MumboAudioLatencyHistogram(sampleMask: sampleMask)
        self.outputLatencyHistogram = MumboAudioLatencyHistogram(sampleMask: sampleMask)
    }

    public func beginMonitoring(nowUptimeNs: UInt64 = mumboMonotonicNowNs()) {
        inputLatencyHistogram.reset()
        outputLatencyHistogram.reset()
        monitoringStartedNs.storeRelaxed(nowUptimeNs)
        lastInputNs.storeRelease(nowUptimeNs)
        lastOutputNs.storeRelease(nowUptimeNs)
        isMonitoringFlag.storeRelease(1)
    }

    public func stopMonitoring() {
        isMonitoringFlag.storeRelease(0)
    }

    /// Real-time safe callback completion stamp for capture (`input`).
    @inline(__always)
    public func recordInputCallback(uptimeNs: UInt64 = mumboMonotonicNowNs()) {
        lastInputNs.storeRelease(uptimeNs)
    }

    /// Real-time safe callback completion stamp for playout (`masterBus`).
    @inline(__always)
    public func recordOutputCallback(uptimeNs: UInt64 = mumboMonotonicNowNs()) {
        lastOutputNs.storeRelease(uptimeNs)
    }

    /// Lock-free 1/8 sampling check for capture (`input`) latency measurement.
    @inline(__always)
    public func shouldSampleInputLatency() -> Bool {
        inputLatencyHistogram.shouldSampleCallback()
    }

    /// Lock-free 1/8 sampling check for playout (`masterBus`) latency measurement.
    @inline(__always)
    public func shouldSampleOutputLatency() -> Bool {
        outputLatencyHistogram.shouldSampleCallback()
    }

    /// Records a sampled capture callback duration in nanoseconds.
    @inline(__always)
    public func recordInputCallbackDuration(_ durationNs: UInt64) {
        inputLatencyHistogram.recordDurationNs(durationNs)
    }

    /// Records a sampled playout callback duration in nanoseconds.
    @inline(__always)
    public func recordOutputCallbackDuration(_ durationNs: UInt64) {
        outputLatencyHistogram.recordDurationNs(durationNs)
    }

    public func latencySnapshot(for direction: MumboAudioDirection) -> MumboAudioLatencyHistogramSnapshot {
        switch direction {
        case .input: return inputLatencyHistogram.snapshot()
        case .output: return outputLatencyHistogram.snapshot()
        }
    }

    public func snapshot() -> MumboAudioCallbackHealthSnapshot {
        MumboAudioCallbackHealthSnapshot(
            isMonitoring: isMonitoringFlag.loadAcquire() != 0,
            monitoringStartedUptimeNs: monitoringStartedNs.loadRelaxed(),
            lastInputCallbackUptimeNs: lastInputNs.loadAcquire(),
            lastOutputCallbackUptimeNs: lastOutputNs.loadAcquire()
        )
    }
}

public enum MumboAudioHealthDecision: Equatable, Sendable {
    case healthy
    case triggerRecovery(
        directions: Set<MumboAudioDirection>,
        attempt: Int,
        nextBackoffSeconds: TimeInterval,
        notifyUser: Bool
    )
    case stalledWaitingBackoff(
        directions: Set<MumboAudioDirection>,
        remainingSeconds: TimeInterval
    )
}

/// Deterministic watchdog state machine detecting bidirectional callback stalls (`> 5s`)
/// with `1 / 2 / 4 / 8 / 16s` exponential backoff and per-episode alert deduplication.
public struct MumboAudioHealthWatchdog: Equatable, Sendable {
    public static let defaultStallThresholdSeconds: TimeInterval = 5.0
    public static let defaultCheckIntervalSeconds: TimeInterval = 1.0
    public static let backoffScheduleSeconds: [TimeInterval] = [1.0, 2.0, 4.0, 8.0, 16.0]

    public let stallThresholdNs: UInt64
    public private(set) var isActiveCall: Bool = false
    public private(set) var backoffAttempt: Int = 0
    public private(set) var nextRecoveryAllowedAtUptimeNs: UInt64 = 0
    public private(set) var stalledDirections: Set<MumboAudioDirection> = []
    public private(set) var didEmitAlertForCurrentEpisode: Bool = false

    public init(stallThresholdSeconds: TimeInterval = defaultStallThresholdSeconds) {
        let clamped = stallThresholdSeconds.isFinite && stallThresholdSeconds > 0
            ? stallThresholdSeconds
            : Self.defaultStallThresholdSeconds
        self.stallThresholdNs = mumboSecondsToNs(clamped)
    }

    public mutating func setActiveCall(_ active: Bool) {
        isActiveCall = active
        if !active {
            reset()
        }
    }

    public mutating func reset() {
        backoffAttempt = 0
        nextRecoveryAllowedAtUptimeNs = 0
        stalledDirections.removeAll()
        didEmitAlertForCurrentEpisode = false
    }

    public mutating func evaluate(
        snapshot: MumboAudioCallbackHealthSnapshot,
        nowUptimeNs: UInt64,
        monitorInput: Bool = true
    ) -> MumboAudioHealthDecision {
        guard isActiveCall, snapshot.isMonitoring else {
            reset()
            return .healthy
        }

        let inputBaseline = max(snapshot.monitoringStartedUptimeNs, snapshot.lastInputCallbackUptimeNs)
        let outputBaseline = max(snapshot.monitoringStartedUptimeNs, snapshot.lastOutputCallbackUptimeNs)

        var stalled = Set<MumboAudioDirection>()
        if monitorInput, mumboElapsedNs(from: inputBaseline, to: nowUptimeNs) > stallThresholdNs {
            stalled.insert(.input)
        }
        if mumboElapsedNs(from: outputBaseline, to: nowUptimeNs) > stallThresholdNs {
            stalled.insert(.output)
        }

        guard !stalled.isEmpty else {
            reset()
            return .healthy
        }

        stalledDirections = stalled

        if nowUptimeNs >= nextRecoveryAllowedAtUptimeNs {
            let idx = min(backoffAttempt, Self.backoffScheduleSeconds.count - 1)
            let delaySeconds = Self.backoffScheduleSeconds[idx]
            backoffAttempt += 1
            nextRecoveryAllowedAtUptimeNs = mumboSaturatingAddNs(nowUptimeNs, mumboSecondsToNs(delaySeconds))
            let shouldNotify = !didEmitAlertForCurrentEpisode
            didEmitAlertForCurrentEpisode = true
            return .triggerRecovery(
                directions: stalled,
                attempt: backoffAttempt,
                nextBackoffSeconds: delaySeconds,
                notifyUser: shouldNotify
            )
        }

        let remainingNs = mumboElapsedNs(from: nowUptimeNs, to: nextRecoveryAllowedAtUptimeNs)
        return .stalledWaitingBackoff(
            directions: stalled,
            remainingSeconds: Double(remainingNs) / 1_000_000_000.0
        )
    }
}

// MARK: - iOS 1.5s Bluetooth Route-Change Mute Intent Protection Lock

/// Protects the user's saved mute intent for `1.5s` after an iOS Bluetooth route change
/// (`.newDeviceAvailable`) so handshake callbacks cannot unexpectedly unmute a muted user.
public struct MumboBluetoothMuteIntentLock: Equatable, Sendable {
    public static let defaultLockDurationSeconds: TimeInterval = 1.5

    public let lockDurationNs: UInt64
    public private(set) var savedMutedIntent: Bool = false
    public private(set) var lockExpiresAtUptimeNs: UInt64 = 0

    public init(lockDurationSeconds: TimeInterval = defaultLockDurationSeconds) {
        let clamped = lockDurationSeconds.isFinite && lockDurationSeconds > 0
            ? lockDurationSeconds
            : Self.defaultLockDurationSeconds
        self.lockDurationNs = mumboSecondsToNs(clamped)
    }

    public mutating func lock(savedMuted: Bool, nowUptimeNs: UInt64) {
        savedMutedIntent = savedMuted
        lockExpiresAtUptimeNs = mumboSaturatingAddNs(nowUptimeNs, lockDurationNs)
    }

    public func isLocked(nowUptimeNs: UInt64) -> Bool {
        lockExpiresAtUptimeNs > 0 && nowUptimeNs < lockExpiresAtUptimeNs
    }

    /// Returns `true` if a system-initiated mute callback should be accepted.
    /// During the `1.5s` protection window, callbacks contradicting `savedMutedIntent` are rejected.
    public mutating func shouldAcceptSystemMuteCallback(
        systemMuted: Bool,
        nowUptimeNs: UInt64
    ) -> Bool {
        guard isLocked(nowUptimeNs: nowUptimeNs) else {
            savedMutedIntent = systemMuted
            return true
        }
        return systemMuted == savedMutedIntent
    }

    /// Updates saved mute intent immediately when the user explicitly toggles mute.
    public mutating func userExplicitlySetMute(_ muted: Bool) {
        savedMutedIntent = muted
        lockExpiresAtUptimeNs = 0
    }
}

// MARK: - Route-Change Debounce & Selected-Device Hot-Plug Fallback Controller

/// Minimal route fingerprint comparing ONLY the selected device IDs, their liveness,
/// sample rate, and channel counts. Unrelated peripheral arrivals/removals and VPIO
/// aggregate metadata updates intentionally produce identical fingerprints.
public struct MumboAudioRouteFingerprint: Equatable, Sendable {
    public let selectedInputDeviceID: String?
    public let selectedOutputDeviceID: String?
    public let isSelectedInputAlive: Bool
    public let isSelectedOutputAlive: Bool
    public let sampleRateHz: Int
    public let inputChannels: Int
    public let outputChannels: Int

    public init(
        selectedInputDeviceID: String?,
        selectedOutputDeviceID: String?,
        isSelectedInputAlive: Bool,
        isSelectedOutputAlive: Bool,
        sampleRateHz: Int,
        inputChannels: Int,
        outputChannels: Int
    ) {
        self.selectedInputDeviceID = selectedInputDeviceID
        self.selectedOutputDeviceID = selectedOutputDeviceID
        self.isSelectedInputAlive = isSelectedInputAlive
        self.isSelectedOutputAlive = isSelectedOutputAlive
        self.sampleRateHz = max(0, sampleRateHz)
        self.inputChannels = max(0, inputChannels)
        self.outputChannels = max(0, outputChannels)
    }
}

/// Pure descriptor for an audio route port used to detect disconnected routes on iOS
/// `.oldDeviceUnavailable` notifications (where `currentRoute` has already switched away).
public struct MumboAudioRoutePortDescriptor: Equatable, Hashable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Result of comparing previous vs. current route ports when a route becomes unavailable.
public struct MumboAudioRouteDisconnectDelta: Equatable, Sendable {
    public let directions: Set<MumboAudioDirection>
    public let disconnectedDeviceNames: [MumboAudioDirection: String]

    public var isEmpty: Bool { directions.isEmpty }

    public init(
        directions: Set<MumboAudioDirection>,
        disconnectedDeviceNames: [MumboAudioDirection: String] = [:]
    ) {
        self.directions = directions
        self.disconnectedDeviceNames = disconnectedDeviceNames
    }
}

public enum MumboAudioRouteChangeReason: String, Equatable, Sendable {
    case deviceUnplugged = "device_unplugged"
    case deviceChanged = "device_changed"
    case formatChanged = "format_changed"
}

public enum MumboAudioRouteChangeDecision: Equatable, Sendable {
    case ignoredUnchanged
    case debouncePending(deadlineUptimeNs: UInt64)
    case rebuildRequired(reason: MumboAudioRouteChangeReason)
    case fallbackToDefault(directions: Set<MumboAudioDirection>, reason: MumboAudioRouteChangeReason)
}

/// Deterministic debouncer for audio route-change events with a strict max-deadline cap.
/// Prevents rebuild loops on unrelated peripheral churn or rapid VPIO aggregate format updates,
/// while guaranteeing selected-device unplug falls back to System Default within `maxDeadlineSeconds`.
public struct MumboAudioRouteChangeDebouncer: Equatable, Sendable {
    public static let defaultDebounceIntervalSeconds: TimeInterval = 0.15
    public static let defaultMaxDeadlineSeconds: TimeInterval = 0.60

    public let debounceIntervalNs: UInt64
    public let maxDeadlineNs: UInt64
    public private(set) var baseline: MumboAudioRouteFingerprint?
    public private(set) var pendingFingerprint: MumboAudioRouteFingerprint?
    public private(set) var pendingSinceUptimeNs: UInt64 = 0
    public private(set) var scheduledDeadlineUptimeNs: UInt64 = 0

    public init(
        debounceIntervalSeconds: TimeInterval = defaultDebounceIntervalSeconds,
        maxDeadlineSeconds: TimeInterval = defaultMaxDeadlineSeconds
    ) {
        let clampedDebounce = debounceIntervalSeconds.isFinite && debounceIntervalSeconds >= 0
            ? debounceIntervalSeconds
            : Self.defaultDebounceIntervalSeconds
        let clampedMax = maxDeadlineSeconds.isFinite && maxDeadlineSeconds >= clampedDebounce
            ? maxDeadlineSeconds
            : max(clampedDebounce, Self.defaultMaxDeadlineSeconds)
        self.debounceIntervalNs = mumboSecondsToNs(clampedDebounce)
        self.maxDeadlineNs = mumboSecondsToNs(clampedMax)
    }

    /// Sets the active route fingerprint baseline and cancels any pending transition.
    public mutating func setBaseline(_ fingerprint: MumboAudioRouteFingerprint) {
        baseline = fingerprint
        clearPending()
    }

    public mutating func reset() {
        baseline = nil
        clearPending()
    }

    /// Evaluates an incoming route snapshot against the current baseline.
    public mutating func ingest(
        _ next: MumboAudioRouteFingerprint,
        nowUptimeNs: UInt64
    ) -> MumboAudioRouteChangeDecision {
        guard let currentBaseline = baseline else {
            baseline = next
            clearPending()
            return .ignoredUnchanged
        }

        if next == currentBaseline {
            clearPending()
            return .ignoredUnchanged
        }

        if pendingFingerprint == nil {
            pendingSinceUptimeNs = nowUptimeNs
        }
        pendingFingerprint = next

        let capDeadline = mumboSaturatingAddNs(pendingSinceUptimeNs, maxDeadlineNs)
        let desiredDeadline = mumboSaturatingAddNs(nowUptimeNs, debounceIntervalNs)
        let effectiveDeadline = min(desiredDeadline, capDeadline)
        scheduledDeadlineUptimeNs = effectiveDeadline

        if nowUptimeNs >= effectiveDeadline {
            baseline = next
            clearPending()
            return Self.classifyDecision(from: currentBaseline, to: next)
        }
        return .debouncePending(deadlineUptimeNs: effectiveDeadline)
    }

    /// Advances the debouncer at `nowUptimeNs`, emitting the final action once the deadline is reached.
    public mutating func poll(nowUptimeNs: UInt64) -> MumboAudioRouteChangeDecision {
        guard let next = pendingFingerprint else {
            return .ignoredUnchanged
        }
        if nowUptimeNs < scheduledDeadlineUptimeNs {
            return .debouncePending(deadlineUptimeNs: scheduledDeadlineUptimeNs)
        }
        let previous = baseline
        baseline = next
        clearPending()
        return Self.classifyDecision(from: previous, to: next)
    }

    /// Compares previous vs. current route ports to detect disconnected directions on iOS
    /// `.oldDeviceUnavailable` notifications, where `session.currentRoute` has already
    /// switched to the fallback built-in route before the callback executes.
    public static func detectDisconnectedRoutePorts(
        previousInputs: [MumboAudioRoutePortDescriptor],
        currentInputs: [MumboAudioRoutePortDescriptor],
        previousOutputs: [MumboAudioRoutePortDescriptor],
        currentOutputs: [MumboAudioRoutePortDescriptor]
    ) -> MumboAudioRouteDisconnectDelta {
        var directions = Set<MumboAudioDirection>()
        var names: [MumboAudioDirection: String] = [:]

        let currentInputIDs = Set(currentInputs.map(\.id))
        if let lostInput = previousInputs.first(where: { !currentInputIDs.contains($0.id) }) {
            directions.insert(.input)
            if !lostInput.name.isEmpty {
                names[.input] = lostInput.name
            }
        }

        let currentOutputIDs = Set(currentOutputs.map(\.id))
        if let lostOutput = previousOutputs.first(where: { !currentOutputIDs.contains($0.id) }) {
            directions.insert(.output)
            if !lostOutput.name.isEmpty {
                names[.output] = lostOutput.name
            }
        }

        return MumboAudioRouteDisconnectDelta(
            directions: directions,
            disconnectedDeviceNames: names
        )
    }

    /// Formats a non-blocking toast message for automatic System Default fallback.
    public static func fallbackToastMessage(
        directions: Set<MumboAudioDirection>,
        deviceNames: [MumboAudioDirection: String] = [:]
    ) -> String {
        let hasInput = directions.contains(.input)
        let hasOutput = directions.contains(.output)
        if hasInput && hasOutput {
            return "Audio devices disconnected. Switched to System Default."
        }
        if hasInput {
            if let name = deviceNames[.input], !name.isEmpty {
                return "Microphone \"\(name)\" disconnected. Switched to System Default."
            }
            return "Microphone disconnected. Switched to System Default."
        }
        if let name = deviceNames[.output], !name.isEmpty {
            return "Speaker \"\(name)\" disconnected. Switched to System Default."
        }
        return "Speaker disconnected. Switched to System Default."
    }

    private mutating func clearPending() {
        pendingFingerprint = nil
        pendingSinceUptimeNs = 0
        scheduledDeadlineUptimeNs = 0
    }

    private static func classifyDecision(
        from previous: MumboAudioRouteFingerprint?,
        to next: MumboAudioRouteFingerprint
    ) -> MumboAudioRouteChangeDecision {
        var unplugged = Set<MumboAudioDirection>()
        if !next.isSelectedInputAlive && (previous?.isSelectedInputAlive ?? true) {
            unplugged.insert(.input)
        }
        if !next.isSelectedOutputAlive && (previous?.isSelectedOutputAlive ?? true) {
            unplugged.insert(.output)
        }
        if !unplugged.isEmpty {
            return .fallbackToDefault(directions: unplugged, reason: .deviceUnplugged)
        }
        if previous?.selectedInputDeviceID != next.selectedInputDeviceID
            || previous?.selectedOutputDeviceID != next.selectedOutputDeviceID {
            return .rebuildRequired(reason: .deviceChanged)
        }
        return .rebuildRequired(reason: .formatChanged)
    }
}

// MARK: - Post-VAD Local Talking Indicator Resolver

/// Pure deterministic resolver for the local participant's avatar `talkingState`.
///
/// Decoupled from pre-VAD `localAudioLevel` so input calibration meters remain live below
/// threshold while the talking ring lights up strictly when post-gate audio is eligible
/// for upstream transmission to the active server channel.
public enum MumboLocalTalkingStateResolver {
    public static func resolve(
        mediaPlaneState: MediaPlaneState,
        isMicrophoneEnabled: Bool,
        isChannelUplinkPaused: Bool,
        loopbackMode: MumboLoopbackMode,
        isLocallyMuted: Bool,
        isLocallyDeafened: Bool,
        isServerMuted: Bool,
        isServerDeafened: Bool,
        transmitMode: MumboTransmitMode,
        isPTTActive: Bool,
        isProcessorActive: Bool,
        isGateOpen: Bool
    ) -> MumboTalkingState {
        // 1. Active voice room, published & enabled mic track, uplink unpaused, loopback inactive.
        guard mediaPlaneState == .connected,
              isMicrophoneEnabled,
              !isChannelUplinkPaused,
              !loopbackMode.isActive else {
            return .passive
        }

        // 2. No local or server mute/deafen suppression.
        guard !isLocallyMuted,
              !isLocallyDeafened,
              !isServerMuted,
              !isServerDeafened else {
            return .passive
        }

        // 3. Real-time capture gate must actually be open for upstream transmission.
        switch transmitMode {
        case .vad:
            return (isProcessorActive && isGateOpen) ? .talking : .passive
        case .ptt:
            return (isPTTActive && isProcessorActive && isGateOpen) ? .talking : .passive
        case .continuous:
            if isProcessorActive {
                return isGateOpen ? .talking : .passive
            }
            // Only when the audio processor is bypassed/inactive in continuous mode, fall back
            // to unmuted & enabled microphone state (already verified by guards 1 and 2).
            return .talking
        }
    }
}
