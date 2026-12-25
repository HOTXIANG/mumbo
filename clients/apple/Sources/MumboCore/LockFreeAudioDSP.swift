import CMumboAtomics
import Darwin
import Foundation

// MARK: - Lock-Free Atomics (macOS 14+ / iOS 17+, Zero Locks, Zero Dependencies)

/// Hardware-barrier atomic primitives safe for real-time audio callback threads on 64-bit Apple platforms.
/// No `NSLock`, no `os_unfair_lock`, no heap allocation, no Objective-C messaging.
public enum MumboLockFreeAtomics {
    @inline(__always)
    public static func loadInt32(_ pointer: UnsafeMutablePointer<Int32>) -> Int32 {
        OSAtomicAdd32Barrier(0, pointer)
    }

    @inline(__always)
    public static func storeInt32(_ value: Int32, to pointer: UnsafeMutablePointer<Int32>) {
        while true {
            let current = OSAtomicAdd32Barrier(0, pointer)
            if current == value || OSAtomicCompareAndSwap32Barrier(current, value, pointer) {
                return
            }
        }
    }

    @inline(__always)
    public static func compareAndSwapInt32(
        old: Int32,
        new: Int32,
        at pointer: UnsafeMutablePointer<Int32>
    ) -> Bool {
        OSAtomicCompareAndSwap32Barrier(old, new, pointer)
    }

    @inline(__always)
    @discardableResult
    public static func incrementInt32(_ pointer: UnsafeMutablePointer<Int32>) -> Int32 {
        OSAtomicIncrement32Barrier(pointer)
    }

    @inline(__always)
    public static func exchangeInt32(_ value: Int32, at pointer: UnsafeMutablePointer<Int32>) -> Int32 {
        while true {
            let current = OSAtomicAdd32Barrier(0, pointer)
            if OSAtomicCompareAndSwap32Barrier(current, value, pointer) {
                return current
            }
        }
    }

    @inline(__always)
    public static func loadBool(_ pointer: UnsafeMutablePointer<Int32>) -> Bool {
        loadInt32(pointer) != 0
    }

    @inline(__always)
    public static func storeBool(_ value: Bool, to pointer: UnsafeMutablePointer<Int32>) {
        storeInt32(value ? 1 : 0, to: pointer)
    }

    @inline(__always)
    public static func loadFloat(_ pointer: UnsafeMutablePointer<Int32>) -> Float {
        let bits = UInt32(bitPattern: loadInt32(pointer))
        let value = Float(bitPattern: bits)
        return value.isFinite ? value : 0.0
    }

    @inline(__always)
    public static func storeFloat(_ value: Float, to pointer: UnsafeMutablePointer<Int32>) {
        let sanitized = value.isFinite ? value : 0.0
        storeInt32(Int32(bitPattern: sanitized.bitPattern), to: pointer)
    }

    @inline(__always)
    public static func loadPointer(
        _ pointer: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    ) -> UnsafeMutableRawPointer? {
        #if _pointerBitWidth(_64)
        return pointer.withMemoryRebound(to: Int64.self, capacity: 1) { int64Ptr in
            UnsafeMutableRawPointer(bitPattern: Int(truncatingIfNeeded: OSAtomicAdd64Barrier(0, int64Ptr)))
        }
        #else
        return pointer.withMemoryRebound(to: Int32.self, capacity: 1) { int32Ptr in
            UnsafeMutableRawPointer(bitPattern: Int(truncatingIfNeeded: OSAtomicAdd32Barrier(0, int32Ptr)))
        }
        #endif
    }

    @inline(__always)
    public static func storePointer(
        _ value: UnsafeMutableRawPointer?,
        to pointer: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    ) {
        while true {
            let current = loadPointer(pointer)
            if current == value || OSAtomicCompareAndSwapPtrBarrier(current, value, pointer) {
                return
            }
        }
    }

    @inline(__always)
    public static func exchangePointer(
        _ value: UnsafeMutableRawPointer?,
        at pointer: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    ) -> UnsafeMutableRawPointer? {
        while true {
            let current = loadPointer(pointer)
            if OSAtomicCompareAndSwapPtrBarrier(current, value, pointer) {
                return current
            }
        }
    }
}

// MARK: - Lock-Free Hazard-Pointer Snapshot Publisher

/// Publishes immutable reference snapshots from a control thread to real-time reader threads.
/// - Reader path (`withCurrentSnapshot`): zero locks, zero heap allocation, zero ObjC messaging.
/// - Writer path (`publish`, `reclaimRetired`): serialized by `controlLock` (never acquired by readers).
/// - Memory safety: retired snapshots are released only after no hazard slot references them.
public final class MumboLockFreeSnapshotSlot<Snapshot: AnyObject>: @unchecked Sendable {
    private static var hazardSlotCount: Int { 8 }

    private let activePtr: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    private let hazardInUse: UnsafeMutablePointer<Int32>
    private let hazardPtrs: UnsafeMutablePointer<UnsafeMutableRawPointer?>

    // Control-thread state only (never touched from audio callback thread).
    private let controlLock = NSLock()
    private var retired: [UnsafeMutableRawPointer] = []

    public init(initial: Snapshot? = nil) {
        activePtr = .allocate(capacity: 1)
        activePtr.initialize(to: initial.map { Unmanaged.passRetained($0).toOpaque() })

        hazardInUse = .allocate(capacity: Self.hazardSlotCount)
        hazardInUse.initialize(repeating: 0, count: Self.hazardSlotCount)

        hazardPtrs = .allocate(capacity: Self.hazardSlotCount)
        hazardPtrs.initialize(repeating: nil, count: Self.hazardSlotCount)
    }

    deinit {
        if let active = MumboLockFreeAtomics.exchangePointer(nil, at: activePtr) {
            Unmanaged<Snapshot>.fromOpaque(active).release()
        }
        for ptr in retired {
            Unmanaged<Snapshot>.fromOpaque(ptr).release()
        }
        retired.removeAll()

        activePtr.deinitialize(count: 1)
        activePtr.deallocate()
        hazardInUse.deinitialize(count: Self.hazardSlotCount)
        hazardInUse.deallocate()
        hazardPtrs.deinitialize(count: Self.hazardSlotCount)
        hazardPtrs.deallocate()
    }

    /// Control-thread API: atomically publishes a new snapshot and retires the previous one.
    public func publish(_ snapshot: Snapshot?) {
        let newRaw = snapshot.map { Unmanaged.passRetained($0).toOpaque() }
        controlLock.lock()
        let oldRaw = MumboLockFreeAtomics.exchangePointer(newRaw, at: activePtr)
        if let oldRaw {
            retired.append(oldRaw)
        }
        reclaimRetiredLocked()
        controlLock.unlock()
    }

    /// Control-thread API: attempts to reclaim retired snapshots that no reader currently holds.
    @discardableResult
    public func reclaimRetired() -> Int {
        controlLock.lock()
        let released = reclaimRetiredLocked()
        controlLock.unlock()
        return released
    }

    /// Control-thread inspection helper for unit tests and diagnostics.
    public var retiredCount: Int {
        controlLock.lock()
        let count = retired.count
        controlLock.unlock()
        return count
    }

    /// Control-thread snapshot accessor (safe off the audio thread).
    public func currentSnapshot() -> Snapshot? {
        withCurrentSnapshot { $0 }
    }

    /// Real-time reader API: acquires a hazard slot, reads the active snapshot without blocking
    /// or allocating, runs `body`, and releases the hazard slot.
    @inline(__always)
    public func withCurrentSnapshot<Result>(_ body: (Snapshot?) -> Result) -> Result {
        var claimedSlot = -1
        for i in 0..<Self.hazardSlotCount {
            if MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: hazardInUse.advanced(by: i)) {
                claimedSlot = i
                break
            }
        }

        // Extremely unlikely (>8 concurrent readers): fail open without blocking.
        guard claimedSlot >= 0 else {
            return body(nil)
        }

        let slotHazard = hazardPtrs.advanced(by: claimedSlot)
        let slotInUse = hazardInUse.advanced(by: claimedSlot)

        var raw: UnsafeMutableRawPointer?
        while true {
            let candidate = MumboLockFreeAtomics.loadPointer(activePtr)
            MumboLockFreeAtomics.storePointer(candidate, to: slotHazard)
            if MumboLockFreeAtomics.loadPointer(activePtr) == candidate {
                raw = candidate
                break
            }
        }

        let snapshot = raw.map { Unmanaged<Snapshot>.fromOpaque($0).takeUnretainedValue() }
        let result = body(snapshot)

        MumboLockFreeAtomics.storePointer(nil, to: slotHazard)
        MumboLockFreeAtomics.storeInt32(0, to: slotInUse)
        return result
    }

    @discardableResult
    private func reclaimRetiredLocked() -> Int {
        guard !retired.isEmpty else { return 0 }
        var released = 0
        var stillInUse: [UnsafeMutableRawPointer] = []
        stillInUse.reserveCapacity(retired.count)

        for ptr in retired {
            var referenced = false
            for i in 0..<Self.hazardSlotCount {
                if MumboLockFreeAtomics.loadPointer(hazardPtrs.advanced(by: i)) == ptr {
                    referenced = true
                    break
                }
            }
            if referenced {
                stillInUse.append(ptr)
            } else {
                Unmanaged<Snapshot>.fromOpaque(ptr).release()
                released += 1
            }
        }

        retired = stillInUse
        return released
    }
}

// MARK: - Lock-Free Audio Metering Storage

/// Snapshot of real-time PCM level telemetry read atomically off the audio thread.
public struct MumboAudioLevelSnapshot: Equatable, Sendable {
    public let rms: Float
    public let peak: Float
    public let frameCount: Int
    public let sampleRateHz: Int
    public let isGateOpen: Bool
    public let hasProcessedFrames: Bool

    public static let empty = MumboAudioLevelSnapshot()

    public init(
        rms: Float = 0.0,
        peak: Float = 0.0,
        frameCount: Int = 0,
        sampleRateHz: Int = 48_000,
        isGateOpen: Bool = false,
        hasProcessedFrames: Bool = false
    ) {
        self.rms = rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0
        self.peak = peak.isFinite ? max(0.0, min(1.0, peak)) : 0.0
        self.frameCount = max(0, frameCount)
        self.sampleRateHz = max(8_000, sampleRateHz)
        self.isGateOpen = isGateOpen
        self.hasProcessedFrames = hasProcessedFrames
    }
}

/// Ballistics and hysteresis parameters for 20–30 FPS UI audio metering and speaking indicators.
public struct MumboAudioLevelBallistics: Equatable, Sendable {
    public static let local = MumboAudioLevelBallistics(
        tauAttackSeconds: 0.015,
        tauReleaseSeconds: 0.140,
        silenceEpsilon: 0.012,
        publishEpsilon: 0.010,
        talkingOnThreshold: 0.045,
        talkingOffThreshold: 0.028,
        talkingHoldSeconds: 0.160
    )

    public static let remote = MumboAudioLevelBallistics(
        tauAttackSeconds: 0.015,
        tauReleaseSeconds: 0.130,
        silenceEpsilon: 0.012,
        publishEpsilon: 0.010,
        talkingOnThreshold: 0.035,
        talkingOffThreshold: 0.020,
        talkingHoldSeconds: 0.180
    )

    public let tauAttackSeconds: TimeInterval
    public let tauReleaseSeconds: TimeInterval
    public let silenceEpsilon: Float
    public let publishEpsilon: Float
    public let talkingOnThreshold: Float
    public let talkingOffThreshold: Float
    public let talkingHoldSeconds: TimeInterval

    public init(
        tauAttackSeconds: TimeInterval = 0.015,
        tauReleaseSeconds: TimeInterval = 0.140,
        silenceEpsilon: Float = 0.012,
        publishEpsilon: Float = 0.010,
        talkingOnThreshold: Float = 0.045,
        talkingOffThreshold: Float = 0.028,
        talkingHoldSeconds: TimeInterval = 0.160
    ) {
        self.tauAttackSeconds = max(0.001, tauAttackSeconds.isFinite ? tauAttackSeconds : 0.015)
        self.tauReleaseSeconds = max(0.001, tauReleaseSeconds.isFinite ? tauReleaseSeconds : 0.140)
        self.silenceEpsilon = max(0.0, min(0.5, silenceEpsilon.isFinite ? silenceEpsilon : 0.012))
        self.publishEpsilon = max(0.0, min(0.5, publishEpsilon.isFinite ? publishEpsilon : 0.010))
        let safeOn = max(0.0, min(1.0, talkingOnThreshold.isFinite ? talkingOnThreshold : 0.045))
        let safeOff = max(0.0, min(safeOn, talkingOffThreshold.isFinite ? talkingOffThreshold : 0.028))
        self.talkingOnThreshold = safeOn
        self.talkingOffThreshold = safeOff
        self.talkingHoldSeconds = max(0.0, talkingHoldSeconds.isFinite ? talkingHoldSeconds : 0.160)
    }
}

/// Output of a single `MumboAudioLevelSmoother` tick.
public struct MumboAudioLevelSmoothResult: Equatable, Sendable {
    public let level: Float
    public let isTalking: Bool
    public let levelChanged: Bool
    public let talkingChanged: Bool

    public init(level: Float, isTalking: Bool, levelChanged: Bool, talkingChanged: Bool) {
        self.level = level
        self.isTalking = isTalking
        self.levelChanged = levelChanged
        self.talkingChanged = talkingChanged
    }
}

/// Result of fusing remote participant signaling (`ActiveSpeakersChanged`) with real-time decoded PCM energy.
public struct MumboRemoteSpeakingFusionResult: Equatable, Sendable {
    public let rawLevel: Float
    public let externalSpeaking: Bool

    public init(rawLevel: Float, externalSpeaking: Bool) {
        self.rawLevel = rawLevel
        self.externalSpeaking = externalSpeaking
    }
}

/// Pure value-type attack/release level smoother with silence deadband and talking hysteresis.
///
/// Guarantees:
/// - Hard mute/deafen/server-mute/PTT-inactive immediately zeroes level and clears talking state.
/// - Silence deadband snaps tiny noise tails cleanly to `0.0` and suppresses redundant UI publishes.
/// - Time-constant-based exponential attack/release feels identical across 20–30 FPS polling rates.
public struct MumboAudioLevelSmoother: Equatable, Sendable {
    public let ballistics: MumboAudioLevelBallistics
    public private(set) var level: Float = 0.0
    public private(set) var isTalking: Bool = false
    private var publishedLevel: Float = 0.0
    private var publishedTalking: Bool = false
    private var holdRemainingSeconds: TimeInterval = 0.0

    public init(ballistics: MumboAudioLevelBallistics = .local) {
        self.ballistics = ballistics
    }

    public mutating func reset() {
        level = 0.0
        isTalking = false
        publishedLevel = 0.0
        publishedTalking = false
        holdRemainingSeconds = 0.0
    }

    /// Advances the smoother by `deltaTimeSeconds` for a new raw level reading.
    @discardableResult
    public mutating func update(
        rawLevel: Float,
        deltaTimeSeconds: TimeInterval,
        isHardMuted: Bool,
        externalSpeaking: Bool = false,
        gateOpen: Bool = false
    ) -> MumboAudioLevelSmoothResult {
        if isHardMuted {
            let levelChanged = publishedLevel != 0.0
            let talkingChanged = publishedTalking
            level = 0.0
            isTalking = false
            publishedLevel = 0.0
            publishedTalking = false
            holdRemainingSeconds = 0.0
            return MumboAudioLevelSmoothResult(
                level: 0.0,
                isTalking: false,
                levelChanged: levelChanged,
                talkingChanged: talkingChanged
            )
        }

        let dt = deltaTimeSeconds.isFinite ? max(0.001, min(0.5, deltaTimeSeconds)) : 0.033
        let clampedRaw = rawLevel.isFinite ? max(0.0, min(1.0, rawLevel)) : 0.0
        let target: Float = clampedRaw < ballistics.silenceEpsilon ? 0.0 : clampedRaw

        let tau = target > level ? ballistics.tauAttackSeconds : ballistics.tauReleaseSeconds
        let alpha = Float(1.0 - exp(-dt / tau))
        var nextLevel = level + (target - level) * alpha
        if !nextLevel.isFinite || (target == 0.0 && nextLevel < ballistics.silenceEpsilon) {
            nextLevel = 0.0
        }
        nextLevel = max(0.0, min(1.0, nextLevel))
        level = nextLevel

        let wantsTalking = gateOpen || externalSpeaking || nextLevel >= ballistics.talkingOnThreshold
        let staysTalking = gateOpen || externalSpeaking || nextLevel >= ballistics.talkingOffThreshold
        let nextTalking: Bool
        if isTalking {
            if staysTalking {
                holdRemainingSeconds = ballistics.talkingHoldSeconds
                nextTalking = true
            } else {
                holdRemainingSeconds = max(0.0, holdRemainingSeconds - dt)
                nextTalking = holdRemainingSeconds > 0.0
            }
        } else if wantsTalking {
            holdRemainingSeconds = ballistics.talkingHoldSeconds
            nextTalking = true
        } else {
            holdRemainingSeconds = 0.0
            nextTalking = false
        }
        isTalking = nextTalking

        let levelChanged = abs(nextLevel - publishedLevel) >= ballistics.publishEpsilon
            || (nextLevel == 0.0 && publishedLevel != 0.0)
        if levelChanged {
            publishedLevel = nextLevel
        }

        let talkingChanged = nextTalking != publishedTalking
        if talkingChanged {
            publishedTalking = nextTalking
        }

        return MumboAudioLevelSmoothResult(
            level: publishedLevel,
            isTalking: publishedTalking,
            levelChanged: levelChanged,
            talkingChanged: talkingChanged
        )
    }

    /// Fuses a remote participant's signaling state (`ActiveSpeakersChanged`) with real-time decoded
    /// playout mix energy when the audio output processor is active.
    public static func fuseRemoteInput(
        activeSpeakerFlag: Bool,
        remoteAudioLevel: Float,
        mixOutputLevel: Float,
        isMixProcessorActive: Bool,
        isSingleEligibleRemote: Bool,
        mixSilenceSeconds: TimeInterval,
        canExtinguishFromMixSilence: Bool,
        holdSeconds: TimeInterval,
        isHardMuted: Bool
    ) -> MumboRemoteSpeakingFusionResult {
        if isHardMuted {
            return MumboRemoteSpeakingFusionResult(rawLevel: 0.0, externalSpeaking: false)
        }

        let safeRemote = remoteAudioLevel.isFinite ? max(0.0, min(1.0, remoteAudioLevel)) : 0.0
        let safeMix = mixOutputLevel.isFinite ? max(0.0, min(1.0, mixOutputLevel)) : 0.0
        let mixConfirmsSilence = isMixProcessorActive
            && canExtinguishFromMixSilence
            && mixSilenceSeconds >= max(0.0, holdSeconds)

        if isMixProcessorActive && isSingleEligibleRemote {
            let fusedLevel = max(safeRemote, safeMix)
            let speaking = mixConfirmsSilence ? false : activeSpeakerFlag
            return MumboRemoteSpeakingFusionResult(rawLevel: fusedLevel, externalSpeaking: speaking)
        }

        if mixConfirmsSilence {
            return MumboRemoteSpeakingFusionResult(rawLevel: 0.0, externalSpeaking: false)
        }

        return MumboRemoteSpeakingFusionResult(rawLevel: safeRemote, externalSpeaking: activeSpeakerFlag)
    }
}

public final class MumboAtomicMeterStorage: @unchecked Sendable {
    private let rmsBits: UnsafeMutablePointer<Int32>
    private let peakBits: UnsafeMutablePointer<Int32>
    private let lastFrameCount: UnsafeMutablePointer<Int32>
    private let activePluginCount: UnsafeMutablePointer<Int32>
    private let sampleRateHz: UnsafeMutablePointer<Int32>

    public init(sampleRateHz: Int = 48_000, bufferFrames: Int = 480) {
        rmsBits = .allocate(capacity: 1)
        rmsBits.initialize(to: 0)
        peakBits = .allocate(capacity: 1)
        peakBits.initialize(to: 0)
        lastFrameCount = .allocate(capacity: 1)
        lastFrameCount.initialize(to: Int32(max(0, bufferFrames)))
        activePluginCount = .allocate(capacity: 1)
        activePluginCount.initialize(to: 0)
        self.sampleRateHz = .allocate(capacity: 1)
        self.sampleRateHz.initialize(to: Int32(max(8_000, sampleRateHz)))
    }

    deinit {
        rmsBits.deinitialize(count: 1)
        rmsBits.deallocate()
        peakBits.deinitialize(count: 1)
        peakBits.deallocate()
        lastFrameCount.deinitialize(count: 1)
        lastFrameCount.deallocate()
        activePluginCount.deinitialize(count: 1)
        activePluginCount.deallocate()
        sampleRateHz.deinitialize(count: 1)
        sampleRateHz.deallocate()
    }

    @inline(__always)
    public func updateFromAudioThread(rms: Float, peak: Float, frameCount: Int, activePlugins: Int) {
        MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, rms.isFinite ? rms : 0.0)), to: rmsBits)
        MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, peak.isFinite ? peak : 0.0)), to: peakBits)
        MumboLockFreeAtomics.storeInt32(Int32(max(0, min(Int(Int32.max), frameCount))), to: lastFrameCount)
        MumboLockFreeAtomics.storeInt32(Int32(max(0, min(Int(Int32.max), activePlugins))), to: activePluginCount)
    }

    @inline(__always)
    public func updateSampleRate(_ rateHz: Int) {
        MumboLockFreeAtomics.storeInt32(Int32(max(8_000, min(Int(Int32.max), rateHz))), to: sampleRateHz)
    }

    @inline(__always)
    public func updateActivePlugins(_ count: Int) {
        MumboLockFreeAtomics.storeInt32(Int32(max(0, min(Int(Int32.max), count))), to: activePluginCount)
    }

    public func resetLevels() {
        MumboLockFreeAtomics.storeFloat(0.0, to: rmsBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: peakBits)
    }

    public func snapshot() -> (rms: Float, peak: Float, activePlugins: Int, sampleRateHz: Int, bufferFrames: Int) {
        (
            rms: MumboLockFreeAtomics.loadFloat(rmsBits),
            peak: MumboLockFreeAtomics.loadFloat(peakBits),
            activePlugins: Int(MumboLockFreeAtomics.loadInt32(activePluginCount)),
            sampleRateHz: Int(MumboLockFreeAtomics.loadInt32(sampleRateHz)),
            bufferFrames: Int(MumboLockFreeAtomics.loadInt32(lastFrameCount))
        )
    }
}

// MARK: - Pure Real-Time DSP Buffer Helpers (Testable in MumboCoreTests)

public enum MumboAudioDSPHelpers {
    public static let int16ToUnit: Float = 1.0 / 32_768.0
    public static let unitToInt16: Float = 32_767.0
    public static let maxSupportedChannels = 2

    /// Replaces NaN / ±Inf with `0.0` and clamps finite samples into `[-1.0, 1.0]`.
    @inline(__always)
    public static func sanitizeUnitSample(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0.0 }
        return max(-1.0, min(1.0, sample))
    }

    /// Computes gain-adjusted, soft-limited RMS and peak for local monitor capture honoring
    /// `MumboInputChannelMapping` with zero heap allocations and NaN/±Inf sanitization.
    public static func computeMappedLevels(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        mapping: MumboInputChannelMapping,
        gain: Float
    ) -> (rms: Float, peak: Float) {
        guard channelCount > 0, frameCount > 0 else { return (0.0, 0.0) }
        let safeGain = MumboMicGainLimiter.sanitizeGain(gain)
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        var sampleCount: Int = 0

        switch mapping.mode {
        case .stereoMix:
            for ch in 0..<channelCount {
                let buf = channels[ch]
                for i in 0..<frameCount {
                    let raw = buf[i]
                    let normalized = raw.isFinite ? raw : 0.0
                    let limited = MumboMicGainLimiter.apply(normalizedSample: normalized, gain: safeGain)
                    let absVal = abs(limited)
                    if absVal > peak { peak = absVal }
                    sumSquares += Double(limited * limited)
                }
            }
            sampleCount = channelCount * frameCount

        case .mono:
            let idx = MumboInputChannelMapping.clampIndex(mapping.monoChannel, deviceChannelCount: channelCount) - 1
            let buf = channels[idx]
            for i in 0..<frameCount {
                let raw = buf[i]
                let normalized = raw.isFinite ? raw : 0.0
                let limited = MumboMicGainLimiter.apply(normalizedSample: normalized, gain: safeGain)
                let absVal = abs(limited)
                if absVal > peak { peak = absVal }
                sumSquares += Double(limited * limited)
            }
            sampleCount = frameCount

        case .stereoPair:
            let leftIdx = MumboInputChannelMapping.clampIndex(mapping.stereoLeftChannel, deviceChannelCount: channelCount) - 1
            let rightIdx = MumboInputChannelMapping.clampIndex(mapping.stereoRightChannel, deviceChannelCount: channelCount) - 1
            let srcL = channels[leftIdx]
            let srcR = channels[rightIdx]
            for i in 0..<frameCount {
                let rawL = srcL[i]
                let rawR = srcR[i]
                let l = MumboMicGainLimiter.apply(normalizedSample: rawL.isFinite ? rawL : 0.0, gain: safeGain)
                let r = MumboMicGainLimiter.apply(normalizedSample: rawR.isFinite ? rawR : 0.0, gain: safeGain)
                let absL = abs(l)
                let absR = abs(r)
                if absL > peak { peak = absL }
                if absR > peak { peak = absR }
                sumSquares += Double(l * l + r * r)
            }
            sampleCount = frameCount * 2
        }

        guard sampleCount > 0 else { return (0.0, 0.0) }
        let rms = Float((sumSquares / Double(sampleCount)).squareRoot())
        return (
            rms: rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0,
            peak: peak.isFinite ? max(0.0, min(1.0, peak)) : 0.0
        )
    }

    /// Blends dry and wet normalized samples safely, guarding against NaN / ±Inf.
    @inline(__always)
    public static func blendDryWet(
        dry: Float,
        wet: Float,
        stageGain: Float,
        mix: Float
    ) -> Float {
        let safeDry = sanitizeUnitSample(dry)
        let safeGain = stageGain.isFinite ? max(0.0, min(4.0, stageGain)) : 1.0
        let safeMix = mix.isFinite ? max(0.0, min(1.0, mix)) : 1.0
        let safeWet = wet.isFinite ? max(-1.0, min(1.0, wet * safeGain)) : 0.0
        return sanitizeUnitSample(safeDry * (1.0 - safeMix) + safeWet * safeMix)
    }

    /// Checks whether a buffer slice contains any non-finite sample (NaN / ±Inf).
    @inline(__always)
    public static func hasNonFiniteSample(_ buffer: UnsafePointer<Float>, count: Int) -> Bool {
        for i in 0..<count where !buffer[i].isFinite {
            return true
        }
        return false
    }

    /// Copies and normalizes non-interleaved Int16-scaled Float32 input into pre-allocated unit buffers,
    /// handling mono↔stereo mapping without overwriting channels.
    public static func normalizeNonInterleaved(
        source: UnsafePointer<UnsafeMutablePointer<Float>>,
        sourceChannels: Int,
        destination: UnsafePointer<UnsafeMutablePointer<Float>>,
        destinationChannels: Int,
        frameOffset: Int,
        frameCount: Int
    ) {
        guard sourceChannels > 0, destinationChannels > 0, frameCount > 0 else { return }

        if sourceChannels == 1 && destinationChannels >= 2 {
            let src = source[0].advanced(by: frameOffset)
            let dstL = destination[0]
            let dstR = destination[1]
            for i in 0..<frameCount {
                let sample = sanitizeUnitSample(src[i] * int16ToUnit)
                dstL[i] = sample
                dstR[i] = sample
            }
        } else if sourceChannels >= 2 && destinationChannels == 1 {
            let srcL = source[0].advanced(by: frameOffset)
            let srcR = source[1].advanced(by: frameOffset)
            let dst = destination[0]
            for i in 0..<frameCount {
                let l = sanitizeUnitSample(srcL[i] * int16ToUnit)
                let r = sanitizeUnitSample(srcR[i] * int16ToUnit)
                dst[i] = (l + r) * 0.5
            }
        } else {
            let count = min(sourceChannels, destinationChannels)
            for ch in 0..<count {
                let src = source[ch].advanced(by: frameOffset)
                let dst = destination[ch]
                for i in 0..<frameCount {
                    dst[i] = sanitizeUnitSample(src[i] * int16ToUnit)
                }
            }
        }
    }

    /// Writes normalized unit buffers back to non-interleaved Int16-scaled Float32 output,
    /// handling mono↔stereo mapping without overwriting channels, and returns post-chain `(rms, peak)`.
    public static func denormalizeNonInterleaved(
        source: UnsafePointer<UnsafeMutablePointer<Float>>,
        sourceChannels: Int,
        destination: UnsafePointer<UnsafeMutablePointer<Float>>,
        destinationChannels: Int,
        frameOffset: Int,
        frameCount: Int
    ) -> (rms: Float, peak: Float) {
        guard sourceChannels > 0, destinationChannels > 0, frameCount > 0 else { return (0.0, 0.0) }

        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        var sampleCount = 0

        if sourceChannels == 1 && destinationChannels >= 2 {
            let src = source[0]
            let dstL = destination[0].advanced(by: frameOffset)
            let dstR = destination[1].advanced(by: frameOffset)
            for i in 0..<frameCount {
                let sample = sanitizeUnitSample(src[i])
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample) * 2.0
                let scaled = sample * unitToInt16
                dstL[i] = scaled
                dstR[i] = scaled
                sampleCount += 2
            }
        } else if sourceChannels >= 2 && destinationChannels == 1 {
            let srcL = source[0]
            let srcR = source[1]
            let dst = destination[0].advanced(by: frameOffset)
            for i in 0..<frameCount {
                let l = sanitizeUnitSample(srcL[i])
                let r = sanitizeUnitSample(srcR[i])
                let sample = sanitizeUnitSample((l + r) * 0.5)
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample)
                dst[i] = sample * unitToInt16
                sampleCount += 1
            }
        } else {
            let count = min(sourceChannels, destinationChannels)
            for ch in 0..<count {
                let src = source[ch]
                let dst = destination[ch].advanced(by: frameOffset)
                for i in 0..<frameCount {
                    let sample = sanitizeUnitSample(src[i])
                    let absSample = abs(sample)
                    if absSample > peak { peak = absSample }
                    sumSquares += Double(sample * sample)
                    dst[i] = sample * unitToInt16
                    sampleCount += 1
                }
            }
        }

        let denom = max(1, sampleCount)
        return (Float((sumSquares / Double(denom)).squareRoot()), peak)
    }

    /// De-interleaves and normalizes Int16-scaled Float32 interleaved samples into non-interleaved unit buffers.
    public static func deinterleaveAndNormalize(
        interleaved: UnsafePointer<Float>,
        sourceChannels: Int,
        destination: UnsafePointer<UnsafeMutablePointer<Float>>,
        destinationChannels: Int,
        frameOffset: Int,
        frameCount: Int
    ) {
        guard sourceChannels > 0, destinationChannels > 0, frameCount > 0 else { return }
        let baseOffset = frameOffset * sourceChannels

        if sourceChannels == 1 && destinationChannels >= 2 {
            let dstL = destination[0]
            let dstR = destination[1]
            for i in 0..<frameCount {
                let sample = sanitizeUnitSample(interleaved[baseOffset + i] * int16ToUnit)
                dstL[i] = sample
                dstR[i] = sample
            }
        } else if sourceChannels >= 2 && destinationChannels == 1 {
            let dst = destination[0]
            for i in 0..<frameCount {
                let idx = baseOffset + i * sourceChannels
                let l = sanitizeUnitSample(interleaved[idx] * int16ToUnit)
                let r = sanitizeUnitSample(interleaved[idx + 1] * int16ToUnit)
                dst[i] = (l + r) * 0.5
            }
        } else {
            let count = min(sourceChannels, destinationChannels)
            for i in 0..<frameCount {
                let idx = baseOffset + i * sourceChannels
                for ch in 0..<count {
                    destination[ch][i] = sanitizeUnitSample(interleaved[idx + ch] * int16ToUnit)
                }
            }
        }
    }

    /// Re-interleaves normalized non-interleaved unit buffers back into Int16-scaled Float32 interleaved output.
    public static func denormalizeAndInterleave(
        source: UnsafePointer<UnsafeMutablePointer<Float>>,
        sourceChannels: Int,
        interleaved: UnsafeMutablePointer<Float>,
        destinationChannels: Int,
        frameOffset: Int,
        frameCount: Int
    ) -> (rms: Float, peak: Float) {
        guard sourceChannels > 0, destinationChannels > 0, frameCount > 0 else { return (0.0, 0.0) }
        let baseOffset = frameOffset * destinationChannels

        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        var sampleCount = 0

        if sourceChannels == 1 && destinationChannels >= 2 {
            let src = source[0]
            for i in 0..<frameCount {
                let sample = sanitizeUnitSample(src[i])
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample) * 2.0
                let scaled = sample * unitToInt16
                let idx = baseOffset + i * destinationChannels
                interleaved[idx] = scaled
                interleaved[idx + 1] = scaled
                sampleCount += 2
            }
        } else if sourceChannels >= 2 && destinationChannels == 1 {
            let srcL = source[0]
            let srcR = source[1]
            for i in 0..<frameCount {
                let l = sanitizeUnitSample(srcL[i])
                let r = sanitizeUnitSample(srcR[i])
                let sample = sanitizeUnitSample((l + r) * 0.5)
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample)
                interleaved[baseOffset + i] = sample * unitToInt16
                sampleCount += 1
            }
        } else {
            let count = min(sourceChannels, destinationChannels)
            for i in 0..<frameCount {
                let idx = baseOffset + i * destinationChannels
                for ch in 0..<count {
                    let sample = sanitizeUnitSample(source[ch][i])
                    let absSample = abs(sample)
                    if absSample > peak { peak = absSample }
                    sumSquares += Double(sample * sample)
                    interleaved[idx + ch] = sample * unitToInt16
                    sampleCount += 1
                }
            }
        }

        let denom = max(1, sampleCount)
        return (Float((sumSquares / Double(denom)).squareRoot()), peak)
    }

    /// Minimum decibel floor for normalized dBFS meter and VAD scaling (`-60.0 dBFS` -> `0.0`).
    public static let meterFloorDBFS: Float = -60.0
    /// Maximum decibel ceiling for normalized dBFS meter and VAD scaling (`0.0 dBFS` -> `1.0`).
    public static let meterCeilingDBFS: Float = 0.0
    /// Minimum linear amplitude clamped before `log10` so silence and denormals stay finite (`-120 dBFS`).
    public static let minimumLogAmplitude: Float = 1e-6

    /// Converts a normalized `[0.0, 1.0]` meter or VAD level to decibels relative to full scale (`[-60.0, 0.0] dBFS`).
    /// Non-finite inputs sanitize safely to `meterFloorDBFS` (`-60.0 dBFS`).
    @inline(__always)
    public static func normalizedToDBFS(_ normalized: Float) -> Float {
        guard normalized.isFinite else { return meterFloorDBFS }
        let clamped = max(0.0, min(1.0, normalized))
        return meterFloorDBFS + clamped * (meterCeilingDBFS - meterFloorDBFS)
    }

    /// Converts a decibel value in `[-60.0, 0.0] dBFS` to the normalized meter/VAD scale `[0.0, 1.0]`.
    /// Non-finite inputs sanitize safely to `0.0`.
    @inline(__always)
    public static func dbfsToNormalized(_ dbfs: Float) -> Float {
        guard dbfs.isFinite else { return 0.0 }
        return max(0.0, min(1.0, (dbfs - meterFloorDBFS) / (meterCeilingDBFS - meterFloorDBFS)))
    }

    /// Converts a linear amplitude (`[0.0, 1.0]`) onto the normalized logarithmic dBFS scale (`[0.0, 1.0]`)
    /// covering `[-60.0 dBFS, 0.0 dBFS]`.
    /// Zero, negative, and non-finite (`NaN`, `±Infinity`) inputs sanitize fail-safe to `0.0`.
    @inline(__always)
    public static func amplitudeToNormalizedDBFS(_ amplitude: Float) -> Float {
        guard amplitude.isFinite, amplitude > 0.0 else { return 0.0 }
        let clamped = max(minimumLogAmplitude, min(1.0, amplitude))
        let dbfs = 20.0 * log10f(clamped)
        return dbfsToNormalized(dbfs)
    }

    /// Formats a normalized `[0.0, 1.0]` meter or VAD threshold level as a human-readable dBFS label.
    public static func formattedDBFS(fromNormalized normalized: Float, showInfinityAtFloor: Bool = false) -> String {
        let clamped = normalized.isFinite ? max(0.0, min(1.0, normalized)) : 0.0
        if showInfinityAtFloor && clamped <= 0.0 {
            return "-∞ dBFS"
        }
        let db = Int(normalizedToDBFS(clamped).rounded())
        return "\(db == 0 ? 0 : db) dBFS"
    }

    /// Combines sanitized RMS and peak linear amplitudes into a responsive logarithmic dBFS
    /// display meter value in `[0.0, 1.0]` mapped over `[-60.0 dBFS, 0.0 dBFS]`.
    @inline(__always)
    public static func displayMeterLevel(rms: Float, peak: Float) -> Float {
        let safeRMS = rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0
        let safePeak = peak.isFinite ? max(0.0, min(1.0, peak)) : 0.0
        return amplitudeToNormalizedDBFS(max(safeRMS, safePeak))
    }

    /// Computes sanitized RMS & peak levels from non-interleaved buffers.
    public static func computeLevelsNonInterleaved(
        from channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameOffset: Int,
        frameCount: Int,
        scale: Float
    ) -> (rms: Float, peak: Float) {
        guard channelCount > 0, frameCount > 0 else { return (0.0, 0.0) }
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        for ch in 0..<channelCount {
            let src = channels[ch].advanced(by: frameOffset)
            for i in 0..<frameCount {
                let sample = sanitizeUnitSample(src[i] * scale)
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample)
            }
        }
        let total = max(1, channelCount * frameCount)
        return (Float((sumSquares / Double(total)).squareRoot()), peak)
    }

    /// Computes sanitized RMS & peak levels from interleaved buffers.
    public static func computeLevelsInterleaved(
        from interleaved: UnsafePointer<Float>,
        channelCount: Int,
        frameOffset: Int,
        frameCount: Int,
        scale: Float
    ) -> (rms: Float, peak: Float) {
        guard channelCount > 0, frameCount > 0 else { return (0.0, 0.0) }
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        let start = frameOffset * channelCount
        let totalSamples = frameCount * channelCount
        for i in 0..<totalSamples {
            let sample = sanitizeUnitSample(interleaved[start + i] * scale)
            let absSample = abs(sample)
            if absSample > peak { peak = absSample }
            sumSquares += Double(sample * sample)
        }
        let total = max(1, totalSamples)
        return (Float((sumSquares / Double(total)).squareRoot()), peak)
    }
}

// MARK: - Lock-Free Pre-Fader Sidechain Envelope Bus (Option B / ADR 0005)

/// Wait-free, zero-allocation atomic envelope bus shared between the capture (`input`) and
/// render (`masterBus1` / `masterBus2`) real-time audio threads.
/// Uses C11 relaxed atomics via `CMumboAtomics` — zero locks, zero CAS loops, zero ObjC.
public final class MumboSidechainEnvelopeBus: @unchecked Sendable {
    public enum Slot: Int, CaseIterable, Sendable {
        case input = 0
        case sidetone = 1
        case masterBus1 = 2
        case masterBus2 = 3
    }

    private let preFaderRMS: [MumboAtomicU32]
    private let duckGains: [MumboAtomicU32]

    public init() {
        let zeroBits = Float(0.0).bitPattern
        let oneBits = Float(1.0).bitPattern
        self.preFaderRMS = Slot.allCases.map { _ in MumboAtomicU32(zeroBits) }
        self.duckGains = Slot.allCases.map { _ in MumboAtomicU32(oneBits) }
    }

    @inline(__always)
    public func publishPreFaderRMS(_ rms: Float, for slot: Slot = .input) {
        let clamped = rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0
        preFaderRMS[slot.rawValue].storeRelaxed(clamped.bitPattern)
    }

    @inline(__always)
    public func loadPreFaderRMS(for slot: Slot = .input) -> Float {
        let value = Float(bitPattern: preFaderRMS[slot.rawValue].loadRelaxed())
        return value.isFinite ? max(0.0, min(1.0, value)) : 0.0
    }

    @inline(__always)
    public func publishDuckGain(_ gain: Float, for slot: Slot) {
        let clamped = gain.isFinite ? max(0.0, min(1.0, gain)) : 1.0
        duckGains[slot.rawValue].storeRelaxed(clamped.bitPattern)
    }

    @inline(__always)
    public func loadDuckGain(for slot: Slot) -> Float {
        let value = Float(bitPattern: duckGains[slot.rawValue].loadRelaxed())
        return value.isFinite ? max(0.0, min(1.0, value)) : 1.0
    }

    public func reset(slot: Slot? = nil) {
        let zeroBits = Float(0.0).bitPattern
        let oneBits = Float(1.0).bitPattern
        if let slot {
            preFaderRMS[slot.rawValue].storeRelaxed(zeroBits)
            duckGains[slot.rawValue].storeRelaxed(oneBits)
        } else {
            for s in Slot.allCases {
                preFaderRMS[s.rawValue].storeRelaxed(zeroBits)
                duckGains[s.rawValue].storeRelaxed(oneBits)
            }
        }
    }
}

/// Configuration for the built-in feed-forward sidechain ducker on `masterBus1` / `masterBus2`.
public struct MumboSidechainDuckingConfig: Codable, Equatable, Sendable {
    public static let `default` = MumboSidechainDuckingConfig()
    public static let disabled = MumboSidechainDuckingConfig(enabled: false)

    public var enabled: Bool
    /// Normalized RMS threshold (`0.001...0.95`) above which ducking engages.
    public var thresholdLinear: Float
    /// Compression ratio (`1.0...20.0`). Default `6:1` gives >16 dB ducking at 0.5 RMS.
    public var ratio: Float
    /// Envelope attack time in seconds (`0.001...0.250`).
    public var attackSeconds: Float
    /// Envelope release time in seconds (`0.010...1.500`).
    public var releaseSeconds: Float
    /// Multiplier applied to the sidechain key RMS (`0.0...2.0`).
    public var sendGain: Float
    /// Maximum attenuation floor in dB (`0.0...48.0`).
    public var maxReductionDB: Float

    public init(
        enabled: Bool = true,
        thresholdLinear: Float = 0.05,
        ratio: Float = 6.0,
        attackSeconds: Float = 0.005,
        releaseSeconds: Float = 0.120,
        sendGain: Float = 1.0,
        maxReductionDB: Float = 24.0
    ) {
        self.enabled = enabled
        self.thresholdLinear = Self.clamp(thresholdLinear, min: 0.001, max: 0.95, fallback: 0.05)
        self.ratio = Self.clamp(ratio, min: 1.0, max: 20.0, fallback: 6.0)
        self.attackSeconds = Self.clamp(attackSeconds, min: 0.001, max: 0.250, fallback: 0.005)
        self.releaseSeconds = Self.clamp(releaseSeconds, min: 0.010, max: 1.500, fallback: 0.120)
        self.sendGain = Self.clamp(sendGain, min: 0.0, max: 2.0, fallback: 1.0)
        self.maxReductionDB = Self.clamp(maxReductionDB, min: 0.0, max: 48.0, fallback: 24.0)
    }

    public var sanitized: MumboSidechainDuckingConfig {
        MumboSidechainDuckingConfig(
            enabled: enabled,
            thresholdLinear: thresholdLinear,
            ratio: ratio,
            attackSeconds: attackSeconds,
            releaseSeconds: releaseSeconds,
            sendGain: sendGain,
            maxReductionDB: maxReductionDB
        )
    }

    public static func gainToDB(_ linearGain: Float) -> Float {
        guard linearGain.isFinite, linearGain > 0.0001 else { return -80.0 }
        return 20.0 * log10f(min(1.0, linearGain))
    }

    private static func clamp(_ value: Float, min lo: Float, max hi: Float, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return Swift.max(lo, Swift.min(hi, value))
    }
}

/// Lock-free, wait-free, zero-allocation feed-forward sidechain ducker.
///
/// Control thread updates parameters via C11 atomics; the single real-time render thread
/// owns the smoothed envelope state exclusively and multiplies samples in place (scale-invariant
/// for both normalized `[-1, 1]` and Int16-scaled `[-32768, 32767]` Float32 buffers).
public final class MumboSidechainDucker: @unchecked Sendable {
    // Control-plane -> RT thread atomics.
    private let enabledAtomic: MumboAtomicU32
    private let thresholdBits: MumboAtomicU32
    private let ratioBits: MumboAtomicU32
    private let attackSecondsBits: MumboAtomicU32
    private let releaseSecondsBits: MumboAtomicU32
    private let sendGainBits: MumboAtomicU32
    private let maxReductionDBBits: MumboAtomicU32
    private let resetEpoch = MumboAtomicU32(0)

    // RT thread -> Control-plane telemetry atomics.
    private let lastGainBits = MumboAtomicU32(Float(1.0).bitPattern)
    private let lastEnvelopeBits = MumboAtomicU32(Float(0.0).bitPattern)

    // RT-thread exclusive state (never accessed from control thread).
    private var rtEnv: Float = 0.0
    private var rtLastGain: Float = 1.0
    private var rtLastResetEpoch: UInt32 = 0
    private var rtCachedRate: Int = 0
    private var rtCachedAttack: Float = -1.0
    private var rtCachedRelease: Float = -1.0
    private var rtCachedMaxReductionDB: Float = -1.0
    private var rtAttackCoeff: Float = 0.0
    private var rtReleaseCoeff: Float = 0.0
    private var rtMinGain: Float = 0.063095734 // -24 dB

    public init(config: MumboSidechainDuckingConfig = .disabled) {
        let s = config.sanitized
        enabledAtomic = MumboAtomicU32(s.enabled ? 1 : 0)
        thresholdBits = MumboAtomicU32(s.thresholdLinear.bitPattern)
        ratioBits = MumboAtomicU32(s.ratio.bitPattern)
        attackSecondsBits = MumboAtomicU32(s.attackSeconds.bitPattern)
        releaseSecondsBits = MumboAtomicU32(s.releaseSeconds.bitPattern)
        sendGainBits = MumboAtomicU32(s.sendGain.bitPattern)
        maxReductionDBBits = MumboAtomicU32(s.maxReductionDB.bitPattern)
    }

    public func updateConfig(_ config: MumboSidechainDuckingConfig) {
        let s = config.sanitized
        thresholdBits.storeRelaxed(s.thresholdLinear.bitPattern)
        ratioBits.storeRelaxed(s.ratio.bitPattern)
        attackSecondsBits.storeRelaxed(s.attackSeconds.bitPattern)
        releaseSecondsBits.storeRelaxed(s.releaseSeconds.bitPattern)
        sendGainBits.storeRelaxed(s.sendGain.bitPattern)
        maxReductionDBBits.storeRelaxed(s.maxReductionDB.bitPattern)
        enabledAtomic.storeRelease(s.enabled ? 1 : 0)
    }

    public func setEnabled(_ enabled: Bool, sendGain: Float? = nil) {
        if let sendGain {
            let safe = sendGain.isFinite ? max(0.0, min(2.0, sendGain)) : 1.0
            sendGainBits.storeRelaxed(safe.bitPattern)
        }
        enabledAtomic.storeRelease(enabled ? 1 : 0)
    }

    public func requestReset() {
        let next = resetEpoch.loadRelaxed() &+ 1
        resetEpoch.storeRelease(next)
        lastGainBits.storeRelaxed(Float(1.0).bitPattern)
        lastEnvelopeBits.storeRelaxed(Float(0.0).bitPattern)
    }

    public var currentGain: Float {
        let value = Float(bitPattern: lastGainBits.loadRelaxed())
        return value.isFinite ? max(0.0, min(1.0, value)) : 1.0
    }

    public var currentEnvelope: Float {
        let value = Float(bitPattern: lastEnvelopeBits.loadRelaxed())
        return value.isFinite ? max(0.0, min(1.0, value)) : 0.0
    }

    public var isEnabled: Bool {
        enabledAtomic.loadAcquire() != 0
    }

    /// Applies per-sample smoothed sidechain ducking gain in place across `channels`.
    /// Strictly zero locks, zero heap allocations, zero ObjC messaging.
    /// Returns the ending linear gain applied to this block (`0.0...1.0`).
    @discardableResult
    public func processNonInterleavedInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleRateHz: Int,
        keyRMS: Float
    ) -> Float {
        guard channelCount > 0, frameCount > 0 else { return rtLastGain }

        let epoch = resetEpoch.loadAcquire()
        if epoch != rtLastResetEpoch {
            rtLastResetEpoch = epoch
            rtEnv = 0.0
            rtLastGain = 1.0
        }

        let enabled = enabledAtomic.loadAcquire() != 0
        let sendGain = Float(bitPattern: sendGainBits.loadRelaxed())
        let safeSendGain = sendGain.isFinite ? max(0.0, min(2.0, sendGain)) : 0.0
        let active = enabled && safeSendGain > 0.0001

        // Fast-path: completely inactive and fully recovered -> zero buffer writes.
        if !active && rtLastGain >= 0.9999 && rtEnv <= 0.0001 {
            rtEnv = 0.0
            rtLastGain = 1.0
            lastGainBits.storeRelaxed(Float(1.0).bitPattern)
            lastEnvelopeBits.storeRelaxed(Float(0.0).bitPattern)
            return 1.0
        }

        let safeRate = max(8_000, sampleRateHz)
        let attack = Float(bitPattern: attackSecondsBits.loadRelaxed())
        let release = Float(bitPattern: releaseSecondsBits.loadRelaxed())
        let safeAttack = attack.isFinite ? max(0.001, min(0.250, attack)) : 0.005
        let safeRelease = release.isFinite ? max(0.010, min(1.500, release)) : 0.120
        if safeRate != rtCachedRate || safeAttack != rtCachedAttack || safeRelease != rtCachedRelease {
            rtCachedRate = safeRate
            rtCachedAttack = safeAttack
            rtCachedRelease = safeRelease
            let sr = Float(safeRate)
            rtAttackCoeff = expf(-1.0 / (safeAttack * sr))
            rtReleaseCoeff = expf(-1.0 / (safeRelease * sr))
        }

        let maxRedDB = Float(bitPattern: maxReductionDBBits.loadRelaxed())
        let safeMaxRedDB = maxRedDB.isFinite ? max(0.0, min(48.0, maxRedDB)) : 24.0
        if safeMaxRedDB != rtCachedMaxReductionDB {
            rtCachedMaxReductionDB = safeMaxRedDB
            rtMinGain = powf(10.0, -safeMaxRedDB / 20.0)
        }

        let rawThreshold = Float(bitPattern: thresholdBits.loadRelaxed())
        let threshold = rawThreshold.isFinite ? max(0.001, min(0.95, rawThreshold)) : 0.05
        let rawRatio = Float(bitPattern: ratioBits.loadRelaxed())
        let ratio = rawRatio.isFinite ? max(1.0, min(20.0, rawRatio)) : 6.0
        let slope = 1.0 - (1.0 / ratio)

        let keyedLevel: Float
        if active {
            let safeKey = keyRMS.isFinite ? max(0.0, min(1.0, keyRMS)) : 0.0
            keyedLevel = min(1.0, safeKey * safeSendGain)
        } else {
            keyedLevel = 0.0
        }

        let atk = rtAttackCoeff
        let rel = rtReleaseCoeff
        let minGain = rtMinGain
        var localEnv = rtEnv
        var endGain: Float = 1.0

        // Single-pass per-frame envelope update applied coherently across all channels.
        for i in 0..<frameCount {
            let coeff = keyedLevel > localEnv ? atk : rel
            localEnv = coeff * localEnv + (1.0 - coeff) * keyedLevel

            let compGain: Float
            if localEnv > threshold && slope > 0.0 {
                let overRatio = localEnv / threshold
                compGain = max(minGain, powf(overRatio, -slope))
            } else {
                compGain = 1.0
            }

            if compGain < 0.99999 {
                for ch in 0..<channelCount {
                    let s = channels[ch][i]
                    channels[ch][i] = s.isFinite ? (s * compGain) : 0.0
                }
            } else {
                for ch in 0..<channelCount where !channels[ch][i].isFinite {
                    channels[ch][i] = 0.0
                }
            }
            endGain = compGain
        }

        if !active && localEnv < 0.0001 {
            localEnv = 0.0
            endGain = 1.0
        }

        rtEnv = localEnv
        rtLastGain = endGain
        lastGainBits.storeRelaxed(endGain.bitPattern)
        lastEnvelopeBits.storeRelaxed(localEnv.bitPattern)
        return endGain
    }
}

// MARK: - Lock-Free SPSC PCM Ring Buffer (Audible Sidetone Monitor)

/// Wait-free, zero-allocation single-producer / single-consumer Float32 PCM ring buffer.
/// Producer writes normalized unit `[-1.0, 1.0]` samples from the capture monitor tap;
/// consumer pulls samples inside a local `AVAudioSourceNode` render callback without touching
/// the uplink capture buffer.
public final class MumboLockFreePCMRingBuffer: @unchecked Sendable {
    public let maxChannels: Int
    public let capacityFrames: Int

    private let capacityU32: UInt32
    private let mask: UInt32
    private let storage: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let writeIndex = MumboAtomicU32(0)
    private let readIndex = MumboAtomicU32(0)
    private let activeSourceChannels = MumboAtomicU32(1)

    /// Rounds `capacityFrames` up to a power of two (minimum 256) for branchless index masking.
    public init(maxChannels: Int = 2, capacityFrames: Int = 16_384) {
        let clampedCh = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, maxChannels))
        let requested = max(256, capacityFrames)
        var pow2 = 256
        while pow2 < requested && pow2 < (1 << 20) {
            pow2 <<= 1
        }
        self.maxChannels = clampedCh
        self.capacityFrames = pow2
        self.capacityU32 = UInt32(pow2)
        self.mask = UInt32(pow2 - 1)

        storage = .allocate(capacity: clampedCh)
        for ch in 0..<clampedCh {
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: pow2)
            buf.initialize(repeating: 0.0, count: pow2)
            storage.advanced(by: ch).initialize(to: buf)
        }
    }

    deinit {
        for ch in 0..<maxChannels {
            let buf = storage[ch]
            buf.deinitialize(count: capacityFrames)
            buf.deallocate()
        }
        storage.deinitialize(count: maxChannels)
        storage.deallocate()
    }

    /// Number of readable frames currently queued (approximate cross-thread snapshot).
    public var availableFrames: Int {
        let w = writeIndex.loadAcquire()
        let r = readIndex.loadAcquire()
        let used = w &- r
        return Int(min(used, capacityU32))
    }

    /// Consumer-only drain: discards queued frames by advancing `readIndex` to the current
    /// `writeIndex` without mutating `writeIndex`, `activeSourceChannels`, or `storage`.
    /// Safe to call after stopping the consumer render callback even while the producer may still run.
    public func drain() {
        let w = writeIndex.loadAcquire()
        readIndex.storeRelease(w)
    }

    /// Full reset when both producer and consumer are confirmed completely stopped and detached.
    /// Never call concurrently with an active producer (`writeNonInterleaved`) or consumer (`readNonInterleaved`).
    public func reset() {
        readIndex.storeRelease(0)
        writeIndex.storeRelease(0)
        activeSourceChannels.storeRelaxed(1)
        for ch in 0..<maxChannels {
            storage[ch].initialize(repeating: 0.0, count: capacityFrames)
        }
    }

    /// Producer API (real-time capture monitor tap): copies read-only unit `[-1, 1]` samples into ring.
    /// Returns the number of frames written; drops excess frames safely if consumer falls behind.
    @discardableResult
    public func writeNonInterleaved(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) -> Int {
        guard channelCount > 0, frameCount > 0 else { return 0 }

        let w = writeIndex.loadRelaxed()
        let r = readIndex.loadAcquire()
        let used = w &- r
        let freeFrames = used <= capacityU32 ? (capacityU32 - used) : 0
        let count = Int(min(UInt32(clamping: frameCount), freeFrames))
        guard count > 0 else { return 0 }

        let srcChannels = min(channelCount, maxChannels)
        for i in 0..<count {
            let slot = Int((w &+ UInt32(i)) & mask)
            for ch in 0..<srcChannels {
                storage[ch][slot] = MumboAudioDSPHelpers.sanitizeUnitSample(channels[ch][i])
            }
            if srcChannels == 1 && maxChannels >= 2 {
                storage[1][slot] = storage[0][slot]
            }
        }

        activeSourceChannels.storeRelaxed(UInt32(srcChannels))
        writeIndex.storeRelease(w &+ UInt32(count))
        return count
    }

    /// Consumer API (real-time local playback render callback): reads queued frames into `channels`,
    /// zero-filling any underrun tail so output stays click-free.
    @discardableResult
    public func readNonInterleaved(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) -> Int {
        guard channelCount > 0, frameCount > 0 else { return 0 }

        let r = readIndex.loadRelaxed()
        let w = writeIndex.loadAcquire()
        let available = w &- r
        let count = Int(min(UInt32(clamping: frameCount), min(available, capacityU32)))
        let srcChannels = Int(max(1, min(UInt32(maxChannels), activeSourceChannels.loadRelaxed())))

        if count > 0 {
            if srcChannels == 1 && channelCount >= 2 {
                let dstL = channels[0]
                let dstR = channels[1]
                for i in 0..<count {
                    let slot = Int((r &+ UInt32(i)) & mask)
                    let sample = storage[0][slot]
                    dstL[i] = sample
                    dstR[i] = sample
                }
            } else if srcChannels >= 2 && channelCount == 1 {
                let dst = channels[0]
                for i in 0..<count {
                    let slot = Int((r &+ UInt32(i)) & mask)
                    dst[i] = (storage[0][slot] + storage[1][slot]) * 0.5
                }
            } else {
                let copyCh = min(srcChannels, channelCount)
                for i in 0..<count {
                    let slot = Int((r &+ UInt32(i)) & mask)
                    for ch in 0..<copyCh {
                        channels[ch][i] = storage[ch][slot]
                    }
                }
            }
            readIndex.storeRelease(r &+ UInt32(count))
        }

        if count < frameCount {
            let zeroCount = frameCount - count
            for ch in 0..<channelCount {
                channels[ch].advanced(by: count).initialize(repeating: 0.0, count: zeroCount)
            }
        }
        return count
    }
}

// MARK: - Lock-Free SPSC Local Loopback Monitor Ring Buffer

/// Strictly lock-free, zero-allocation, zero-ObjC single-producer / single-consumer
/// planar Float32 ring buffer for local post-DSP / post-VAD-gate audio loopback monitoring.
///
/// Safety & real-time guarantees:
/// - Single producer (capture callback) advances `writeIndex` with `storeRelease`.
/// - Single consumer (render callback) advances `readIndex` with `storeRelease`.
/// - Fixed power-of-two capacity allocated once at `init` and released in `deinit`.
/// - Non-finite input samples (`NaN`, `±Infinity`) are sanitized to `0.0`.
/// - Preserves strict SPSC ownership of `readIndex`: on overflow, writes are capped to
///   available free space (`capacityFrames - used`) and dropped frame count is incremented.
public final class MumboLockFreeMonitorRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let maxChannels: Int

    private let indexMask: UInt64
    private let storage: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let writeIndex = MumboAtomicU64(0)
    private let readIndex = MumboAtomicU64(0)
    private let activeChannels = MumboAtomicU32(1)
    private let latestRMSBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let latestPeakBits = MumboAtomicU32(Float(0.0).bitPattern)
    private let droppedFrameCount = MumboAtomicU64(0)

    /// Creates a ring buffer whose frame capacity is rounded up to a power of two.
    public init(capacityFrames: Int = 16_384, maxChannels: Int = 2) {
        let clampedChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, maxChannels))
        let requested = max(256, capacityFrames)
        var pow2 = 1
        while pow2 < requested && pow2 < (1 << 20) {
            pow2 <<= 1
        }
        self.capacityFrames = pow2
        self.maxChannels = clampedChannels
        self.indexMask = UInt64(pow2 - 1)

        self.storage = .allocate(capacity: clampedChannels)
        for ch in 0..<clampedChannels {
            let channelBuffer = UnsafeMutablePointer<Float>.allocate(capacity: pow2)
            channelBuffer.initialize(repeating: 0.0, count: pow2)
            self.storage.advanced(by: ch).initialize(to: channelBuffer)
        }
    }

    deinit {
        for ch in 0..<maxChannels {
            storage[ch].deinitialize(count: capacityFrames)
            storage[ch].deallocate()
        }
        storage.deinitialize(count: maxChannels)
        storage.deallocate()
    }

    /// Number of unread frames currently queued in the buffer (approximate across threads).
    public var availableFramesToRead: Int {
        let w = writeIndex.loadAcquire()
        let r = readIndex.loadAcquire()
        guard w >= r else { return 0 }
        return Int(min(UInt64(capacityFrames), w - r))
    }

    /// Total frames dropped due to buffer overflow since last `reset()`.
    public var totalDroppedFrames: UInt64 {
        droppedFrameCount.loadRelaxed()
    }

    /// Latest normalized RMS/peak levels observed on the producer side (lock-free).
    public func meterLevels() -> (rms: Float, peak: Float) {
        let rms = Float(bitPattern: latestRMSBits.loadRelaxed())
        let peak = Float(bitPattern: latestPeakBits.loadRelaxed())
        return (
            rms.isFinite ? max(0.0, min(1.0, rms)) : 0.0,
            peak.isFinite ? max(0.0, min(1.0, peak)) : 0.0
        )
    }

    /// Clears queued audio and telemetry levels. Safe to call when producer/consumer are paused
    /// or transitioning between loopback sessions.
    public func reset() {
        let w = writeIndex.loadAcquire()
        readIndex.storeRelease(w)
        latestRMSBits.storeRelaxed(Float(0.0).bitPattern)
        latestPeakBits.storeRelaxed(Float(0.0).bitPattern)
        droppedFrameCount.storeRelaxed(0)
    }

    /// Real-time producer API: copies normalized non-interleaved Float32 frames into the ring buffer.
    /// Zero locks, zero allocations, zero Objective-C messaging.
    ///
    /// - Parameters:
    ///   - channels: Source planar channel buffer pointers.
    ///   - channelCount: Number of valid channels in `channels`.
    ///   - frameCount: Number of frames per channel to write.
    ///   - sampleScale: Scale converting raw samples into normalized `[-1.0, 1.0]`
    ///     (use `MumboAudioDSPHelpers.int16ToUnit` for LiveKit's Int16-scaled Float32 buffers).
    /// - Returns: Number of frames written (`0...frameCount`).
    @discardableResult
    public func write(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        sampleScale: Float = 1.0
    ) -> Int {
        guard channelCount > 0, frameCount > 0 else { return 0 }
        let safeScale: Float = (sampleScale.isFinite && sampleScale > 0) ? sampleScale : 0.0
        let copyChannels = min(channelCount, maxChannels)

        let w = writeIndex.loadRelaxed()
        let r = readIndex.loadAcquire()
        let used = w >= r ? min(UInt64(capacityFrames), w - r) : 0
        let free = UInt64(capacityFrames) - used
        let requested = UInt64(frameCount)
        let toWrite = Int(min(requested, free))

        if requested > free {
            let dropped = droppedFrameCount.loadRelaxed() &+ (requested - free)
            droppedFrameCount.storeRelaxed(dropped)
        }
        guard toWrite > 0 else {
            return 0
        }

        let startOffset = Int(w & indexMask)
        let firstPart = min(toWrite, capacityFrames - startOffset)
        let secondPart = toWrite - firstPart

        var sumSquares: Double = 0.0
        var peak: Float = 0.0

        for ch in 0..<copyChannels {
            let src = channels[ch]
            let dst = storage[ch]
            for i in 0..<firstPart {
                let sample = MumboAudioDSPHelpers.sanitizeUnitSample(src[i] * safeScale)
                dst[startOffset + i] = sample
                let absVal = abs(sample)
                if absVal > peak { peak = absVal }
                sumSquares += Double(sample * sample)
            }
            for i in 0..<secondPart {
                let sample = MumboAudioDSPHelpers.sanitizeUnitSample(src[firstPart + i] * safeScale)
                dst[i] = sample
                let absVal = abs(sample)
                if absVal > peak { peak = absVal }
                sumSquares += Double(sample * sample)
            }
        }

        let totalSamples = Double(max(1, copyChannels * toWrite))
        let rms = Float((sumSquares / totalSamples).squareRoot())
        latestRMSBits.storeRelaxed((rms.isFinite ? min(1.0, max(0.0, rms)) : 0.0).bitPattern)
        latestPeakBits.storeRelaxed((peak.isFinite ? min(1.0, max(0.0, peak)) : 0.0).bitPattern)

        activeChannels.storeRelease(UInt32(copyChannels))
        writeIndex.storeRelease(w &+ UInt64(toWrite))
        return toWrite
    }

    /// Real-time consumer API: reads up to `frameCount` frames into output planar buffers,
    /// applying `gain` (or outputting silence if `muted == true` while still draining queued frames).
    /// Any remaining tail frames when fewer than `frameCount` are queued are zero-filled.
    /// Zero locks, zero allocations, zero Objective-C messaging.
    ///
    /// - Returns: Number of frames read from the ring buffer (`0...frameCount`).
    @discardableResult
    public func read(
        into channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        gain: Float = 1.0,
        muted: Bool = false
    ) -> Int {
        guard channelCount > 0, frameCount > 0 else { return 0 }
        let safeGain: Float = (!muted && gain.isFinite && gain > 0) ? min(1.0, gain) : 0.0

        let r = readIndex.loadRelaxed()
        let w = writeIndex.loadAcquire()
        let avail = w >= r ? min(UInt64(capacityFrames), w - r) : 0
        let toRead = Int(min(UInt64(frameCount), avail))
        let srcChannels = max(1, min(maxChannels, Int(activeChannels.loadAcquire())))

        if toRead > 0 {
            let startOffset = Int(r & indexMask)
            let firstPart = min(toRead, capacityFrames - startOffset)
            let secondPart = toRead - firstPart

            if safeGain <= 0.0 {
                for ch in 0..<channelCount {
                    let dst = channels[ch]
                    for i in 0..<toRead {
                        dst[i] = 0.0
                    }
                }
            } else {
                for ch in 0..<channelCount {
                    let srcIdx = ch < srcChannels ? ch : 0
                    let src = storage[srcIdx]
                    let dst = channels[ch]
                    for i in 0..<firstPart {
                        dst[i] = MumboAudioDSPHelpers.sanitizeUnitSample(src[startOffset + i] * safeGain)
                    }
                    for i in 0..<secondPart {
                        dst[firstPart + i] = MumboAudioDSPHelpers.sanitizeUnitSample(src[i] * safeGain)
                    }
                }
            }
            readIndex.storeRelease(r &+ UInt64(toRead))
        }

        if toRead < frameCount {
            for ch in 0..<channelCount {
                let dst = channels[ch]
                for i in toRead..<frameCount {
                    dst[i] = 0.0
                }
            }
        }
        return toRead
    }
}
