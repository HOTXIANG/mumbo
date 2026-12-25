import Foundation

/// Configuration for `MumboTargetSpeechAGC` (Post-VAD LUFS/RMS leveling driven by `p_target`).
public struct MumboTargetSpeechAGCConfig: Codable, Equatable, Hashable, Sendable {
    /// Target normalized speech RMS (~ -18 dBFS / LUFS speech target).
    public var targetRMS: Float
    /// Minimum target-speaker probability `p_target ∈ [0, 1]` required to update gain envelope.
    /// Below this threshold (silence or competing background talker), gain freezes to prevent noise pumping.
    public var minSpeechProbability: Float
    /// Minimum normalized input RMS below which gain updates freeze.
    public var minInputRMS: Float
    /// Minimum linear gain clamp (-12 dB default).
    public var minGain: Float
    /// Maximum linear gain clamp (+12 dB default).
    public var maxGain: Float
    /// Attack time constant in seconds when reducing gain on loud speech.
    public var attackSeconds: Float
    /// Release time constant in seconds when boosting quiet target speech.
    public var releaseSeconds: Float
    /// True-peak soft-limiter ceiling in normalized `[-1, 1]` space (default `-1.0 dBTP ≈ 0.89125`).
    public var limiterCeiling: Float

    public static let `default` = MumboTargetSpeechAGCConfig()

    public init(
        targetRMS: Float = 0.125,
        minSpeechProbability: Float = 0.45,
        minInputRMS: Float = 0.005,
        minGain: Float = 0.25,
        maxGain: Float = 4.0,
        attackSeconds: Float = 0.030,
        releaseSeconds: Float = 0.300,
        limiterCeiling: Float = 0.89125
    ) {
        self.targetRMS = Self.sanitize(targetRMS, fallback: 0.125, min: 0.01, max: 0.7)
        self.minSpeechProbability = Self.sanitize(minSpeechProbability, fallback: 0.45, min: 0.05, max: 0.99)
        self.minInputRMS = Self.sanitize(minInputRMS, fallback: 0.005, min: 0.0001, max: 0.25)
        let safeMinGain = Self.sanitize(minGain, fallback: 0.25, min: 0.05, max: 1.0)
        self.minGain = safeMinGain
        self.maxGain = Self.sanitize(maxGain, fallback: 4.0, min: safeMinGain, max: 16.0)
        self.attackSeconds = Self.sanitize(attackSeconds, fallback: 0.030, min: 0.002, max: 2.0)
        self.releaseSeconds = Self.sanitize(releaseSeconds, fallback: 0.300, min: 0.010, max: 5.0)
        self.limiterCeiling = Self.sanitize(limiterCeiling, fallback: 0.89125, min: 0.2, max: 0.999)
    }

    private static func sanitize(_ value: Float, fallback: Float, min lo: Float, max hi: Float) -> Float {
        guard value.isFinite else { return fallback }
        return Swift.max(lo, Swift.min(hi, value))
    }
}

/// Lock-free, zero-allocation, real-time thread-safe Post-VAD LUFS/RMS Automatic Gain Control
/// driven by target-speech probability `targetSpeechProb ∈ [0, 1]`.
///
/// Audio callback invariants:
/// - Zero locks (`NSLock`, `os_unfair_lock`, etc.).
/// - Zero heap allocations and zero Objective-C messaging.
/// - Freezes gain during silence and low-probability background speech (no noise pumping).
/// - Automatically bypassed in Hi-Res / `music_hifi` mode.
/// - Sanitizes NaN / ±Inf samples safely without crashing or poisoning the envelope.
public final class MumboTargetSpeechAGC: @unchecked Sendable {
    private let enabledFlag: UnsafeMutablePointer<Int32>
    private let bypassedFlag: UnsafeMutablePointer<Int32>
    private let resetRequestedFlag: UnsafeMutablePointer<Int32>

    private let targetRMSBits: UnsafeMutablePointer<Int32>
    private let minSpeechProbBits: UnsafeMutablePointer<Int32>
    private let minInputRMSBits: UnsafeMutablePointer<Int32>
    private let minGainBits: UnsafeMutablePointer<Int32>
    private let maxGainBits: UnsafeMutablePointer<Int32>
    private let attackSecondsBits: UnsafeMutablePointer<Int32>
    private let releaseSecondsBits: UnsafeMutablePointer<Int32>
    private let limiterCeilingBits: UnsafeMutablePointer<Int32>

    private let publishedGainBits: UnsafeMutablePointer<Int32>
    private let publishedEnvelopeBits: UnsafeMutablePointer<Int32>

    // Audio-thread-owned DSP state (never mutated concurrently from control threads).
    private var smoothedRMS: Float = 0.0
    private var currentGain: Float = 1.0

    public init(config: MumboTargetSpeechAGCConfig = .default, enabled: Bool = true) {
        enabledFlag = .allocate(capacity: 1)
        bypassedFlag = .allocate(capacity: 1)
        resetRequestedFlag = .allocate(capacity: 1)
        targetRMSBits = .allocate(capacity: 1)
        minSpeechProbBits = .allocate(capacity: 1)
        minInputRMSBits = .allocate(capacity: 1)
        minGainBits = .allocate(capacity: 1)
        maxGainBits = .allocate(capacity: 1)
        attackSecondsBits = .allocate(capacity: 1)
        releaseSecondsBits = .allocate(capacity: 1)
        limiterCeilingBits = .allocate(capacity: 1)
        publishedGainBits = .allocate(capacity: 1)
        publishedEnvelopeBits = .allocate(capacity: 1)

        enabledFlag.initialize(to: enabled ? 1 : 0)
        bypassedFlag.initialize(to: 0)
        resetRequestedFlag.initialize(to: 0)
        targetRMSBits.initialize(to: Int32(bitPattern: config.targetRMS.bitPattern))
        minSpeechProbBits.initialize(to: Int32(bitPattern: config.minSpeechProbability.bitPattern))
        minInputRMSBits.initialize(to: Int32(bitPattern: config.minInputRMS.bitPattern))
        minGainBits.initialize(to: Int32(bitPattern: config.minGain.bitPattern))
        maxGainBits.initialize(to: Int32(bitPattern: config.maxGain.bitPattern))
        attackSecondsBits.initialize(to: Int32(bitPattern: config.attackSeconds.bitPattern))
        releaseSecondsBits.initialize(to: Int32(bitPattern: config.releaseSeconds.bitPattern))
        limiterCeilingBits.initialize(to: Int32(bitPattern: config.limiterCeiling.bitPattern))
        publishedGainBits.initialize(to: Int32(bitPattern: Float(1.0).bitPattern))
        publishedEnvelopeBits.initialize(to: 0)
    }

    deinit {
        enabledFlag.deinitialize(count: 1); enabledFlag.deallocate()
        bypassedFlag.deinitialize(count: 1); bypassedFlag.deallocate()
        resetRequestedFlag.deinitialize(count: 1); resetRequestedFlag.deallocate()
        targetRMSBits.deinitialize(count: 1); targetRMSBits.deallocate()
        minSpeechProbBits.deinitialize(count: 1); minSpeechProbBits.deallocate()
        minInputRMSBits.deinitialize(count: 1); minInputRMSBits.deallocate()
        minGainBits.deinitialize(count: 1); minGainBits.deallocate()
        maxGainBits.deinitialize(count: 1); maxGainBits.deallocate()
        attackSecondsBits.deinitialize(count: 1); attackSecondsBits.deallocate()
        releaseSecondsBits.deinitialize(count: 1); releaseSecondsBits.deallocate()
        limiterCeilingBits.deinitialize(count: 1); limiterCeilingBits.deallocate()
        publishedGainBits.deinitialize(count: 1); publishedGainBits.deallocate()
        publishedEnvelopeBits.deinitialize(count: 1); publishedEnvelopeBits.deallocate()
    }

    public func setEnabled(_ enabled: Bool) {
        MumboLockFreeAtomics.storeBool(enabled, to: enabledFlag)
    }

    public var isEnabled: Bool {
        MumboLockFreeAtomics.loadBool(enabledFlag)
    }

    /// Sets Hi-Res / `music_hifi` auto-bypass lock-free.
    public func setBypassed(_ bypassed: Bool) {
        MumboLockFreeAtomics.storeBool(bypassed, to: bypassedFlag)
    }

    public var isBypassed: Bool {
        MumboLockFreeAtomics.loadBool(bypassedFlag)
    }

    public func updateConfig(_ config: MumboTargetSpeechAGCConfig) {
        MumboLockFreeAtomics.storeFloat(config.targetRMS, to: targetRMSBits)
        MumboLockFreeAtomics.storeFloat(config.minSpeechProbability, to: minSpeechProbBits)
        MumboLockFreeAtomics.storeFloat(config.minInputRMS, to: minInputRMSBits)
        MumboLockFreeAtomics.storeFloat(config.minGain, to: minGainBits)
        MumboLockFreeAtomics.storeFloat(config.maxGain, to: maxGainBits)
        MumboLockFreeAtomics.storeFloat(config.attackSeconds, to: attackSecondsBits)
        MumboLockFreeAtomics.storeFloat(config.releaseSeconds, to: releaseSecondsBits)
        MumboLockFreeAtomics.storeFloat(config.limiterCeiling, to: limiterCeilingBits)
    }

    /// Requests a lock-free reset of the internal envelope and gain on the next audio callback.
    public func requestReset() {
        MumboLockFreeAtomics.storeBool(true, to: resetRequestedFlag)
    }

    /// Reads the latest applied linear gain atomically off the audio thread.
    public var appliedGain: Float {
        MumboLockFreeAtomics.loadFloat(publishedGainBits)
    }

    /// Reads the latest tracked normalized speech RMS envelope atomically off the audio thread.
    public var trackedEnvelopeRMS: Float {
        MumboLockFreeAtomics.loadFloat(publishedEnvelopeBits)
    }

    /// Processes non-interleaved PCM channels in place on the real-time audio thread.
    /// - Parameters:
    ///   - channels: Non-interleaved channel pointers.
    ///   - channelCount: Number of valid channels.
    ///   - frameCount: Number of frames per channel.
    ///   - sampleRateHz: Stream sample rate (typically 48,000 Hz).
    ///   - targetSpeechProbability: `p_target ∈ [0, 1]` from L1/L2a/L2b BVC (or VAD gate fallback `1.0` / `0.0`).
    ///   - sampleScale: Multiplier converting buffer samples to unit `[-1, 1]` space
    ///     (`1.0` for unit Float32, `MumboAudioDSPHelpers.int16ToUnit` for LiveKit Int16-scaled Float32).
    /// - Returns: The linear gain applied to this frame block (`1.0` when bypassed or disabled).
    @discardableResult
    public func processNonInterleavedInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleRateHz: Int,
        targetSpeechProbability: Float,
        sampleScale: Float = 1.0
    ) -> Float {
        if MumboLockFreeAtomics.compareAndSwapInt32(old: 1, new: 0, at: resetRequestedFlag) {
            smoothedRMS = 0.0
            currentGain = 1.0
            MumboLockFreeAtomics.storeFloat(1.0, to: publishedGainBits)
            MumboLockFreeAtomics.storeFloat(0.0, to: publishedEnvelopeBits)
        }

        guard channelCount > 0, frameCount > 0 else {
            return currentGain
        }

        if MumboLockFreeAtomics.loadBool(bypassedFlag) || !MumboLockFreeAtomics.loadBool(enabledFlag) {
            MumboLockFreeAtomics.storeFloat(1.0, to: publishedGainBits)
            return 1.0
        }

        let safeScale: Float = (sampleScale.isFinite && sampleScale > 0.0) ? sampleScale : 1.0
        let invScale: Float = 1.0 / safeScale
        let prob: Float = targetSpeechProbability.isFinite
            ? max(0.0, min(1.0, targetSpeechProbability))
            : 0.0

        // Pass 1: sanitize non-finite samples and compute normalized block RMS.
        var sumSq: Double = 0.0
        let totalSamples = channelCount * frameCount
        for ch in 0..<channelCount {
            let ptr = channels[ch]
            for i in 0..<frameCount {
                let raw = ptr[i]
                if raw.isFinite {
                    let norm = Double(raw * safeScale)
                    sumSq += norm * norm
                } else {
                    ptr[i] = 0.0
                }
            }
        }

        let blockRMS = Float(sqrt(sumSq / Double(max(1, totalSamples))))
        let targetRMS = MumboLockFreeAtomics.loadFloat(targetRMSBits)
        let minProb = MumboLockFreeAtomics.loadFloat(minSpeechProbBits)
        let minInputRMS = MumboLockFreeAtomics.loadFloat(minInputRMSBits)
        let minGain = MumboLockFreeAtomics.loadFloat(minGainBits)
        let maxGain = MumboLockFreeAtomics.loadFloat(maxGainBits)
        let attackSec = max(0.002, MumboLockFreeAtomics.loadFloat(attackSecondsBits))
        let releaseSec = max(0.010, MumboLockFreeAtomics.loadFloat(releaseSecondsBits))
        let ceiling = max(0.2, min(0.999, MumboLockFreeAtomics.loadFloat(limiterCeilingBits)))

        let dt = Float(frameCount) / Float(max(8_000, sampleRateHz))

        // Update envelope and target gain ONLY when target speech probability and RMS exceed floor.
        // During silence or competing background talkers (prob < minProb), currentGain stays frozen.
        if prob >= minProb && blockRMS >= minInputRMS {
            let weight = min(1.0, max(0.0, (prob - minProb) / max(0.05, 1.0 - minProb)))
            if smoothedRMS <= 0.0 {
                smoothedRMS = blockRMS
            } else {
                let envAlpha = min(1.0, (1.0 - exp(-dt / 0.080)) * (0.35 + 0.65 * weight))
                smoothedRMS += envAlpha * (blockRMS - smoothedRMS)
            }

            let desiredGain = max(minGain, min(maxGain, targetRMS / max(minInputRMS, smoothedRMS)))
            let tau = desiredGain < currentGain ? attackSec : releaseSec
            let gainAlpha = min(1.0, (1.0 - exp(-dt / tau)) * (0.25 + 0.75 * weight))
            currentGain += gainAlpha * (desiredGain - currentGain)
            if !currentGain.isFinite {
                currentGain = 1.0
            }
            currentGain = max(minGain, min(maxGain, currentGain))
        }

        // Pass 2: apply gain and soft-knee true-peak ceiling limiter in normalized domain.
        let kneeStart = ceiling * 0.85
        let kneeSpan = max(1e-4, ceiling - kneeStart)
        for ch in 0..<channelCount {
            let ptr = channels[ch]
            for i in 0..<frameCount {
                let norm = ptr[i] * safeScale * currentGain
                let mag = abs(norm)
                let limited: Float
                if mag <= kneeStart {
                    limited = norm
                } else {
                    let excess = mag - kneeStart
                    let compressed = kneeStart + kneeSpan * tanh(excess / kneeSpan)
                    let clamped = min(ceiling, compressed)
                    limited = norm >= 0.0 ? clamped : -clamped
                }
                ptr[i] = limited * invScale
            }
        }

        MumboLockFreeAtomics.storeFloat(currentGain, to: publishedGainBits)
        MumboLockFreeAtomics.storeFloat(smoothedRMS, to: publishedEnvelopeBits)
        return currentGain
    }
}
