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
