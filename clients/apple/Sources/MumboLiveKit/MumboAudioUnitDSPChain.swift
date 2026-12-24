import AVFoundation
import Foundation
import os

/// Real-time safe AudioUnit / AUv3 DSP chain running inside LiveKit's audio processing callbacks.
///
/// Key contract: LiveKit's `LKAudioBuffer.rawBuffer(forChannel:)` provides non-interleaved Float32
/// samples scaled to the Int16 range `[-32768.0, 32767.0]`, NOT normalized `[-1.0, 1.0]`.
/// This chain normalizes before invoking each `AUAudioUnit.renderBlock`, clamps the output to
/// `[-1.0, 1.0]`, and scales back to `[-32768.0, 32767.0]` when writing in place.
public final class MumboAudioUnitDSPChain: @unchecked Sendable {
    public struct Slot {
        public let pluginID: String
        public let audioUnit: AVAudioUnit
        public let renderBlock: AURenderBlock
        public let stageGain: Float
        public var bypassed: Bool

        public init(pluginID: String, audioUnit: AVAudioUnit, stageGain: Float, bypassed: Bool = false) {
            self.pluginID = pluginID
            self.audioUnit = audioUnit
            self.renderBlock = audioUnit.auAudioUnit.renderBlock
            self.stageGain = stageGain
            self.bypassed = bypassed
        }
    }

    public struct MeterReading: Equatable, Sendable {
        public let rms: Float
        public let peak: Float
        public let activePluginCount: Int
        public let sampleRateHz: Int
        public let bufferFrames: Int
    }

    private static let int16ToUnit: Float = 1.0 / 32_768.0
    private static let unitToInt16: Float = 32_767.0
    private static let maxSupportedChannels = 2
    private static let defaultMaxFrames = 1_024

    private let trackKey: String
    private var lock = os_unfair_lock_s()

    private var slots: [Slot] = []
    private var sampleRateHz: Int = 48_000
    private var channelCount: Int = 1
    private var allocatedFrames: Int = 0
    private var lastFrameCount: Int = 480

    // Pre-allocated scratch buffers (never allocated inside audio callback).
    private var dryBuffers: [UnsafeMutablePointer<Float>] = []
    private var wetBuffers: [UnsafeMutablePointer<Float>] = []
    private var inputABLStorage: UnsafeMutableRawPointer?
    private var outputABLStorage: UnsafeMutableRawPointer?
    private var inputABLByteSize: Int = 0
    private var outputABLByteSize: Int = 0

    // Metering (protected by lock).
    private var lastRMS: Float = 0.0
    private var lastPeak: Float = 0.0

    // Pending auto-bypass notifications delivered asynchronously off the audio thread.
    private var onSlotAutoBypassed: (@Sendable (String, String) -> Void)?

    public init(trackKey: String) {
        self.trackKey = trackKey
        os_unfair_lock_lock(&lock)
        allocateBuffersLocked(channels: 1, maxFrames: Self.defaultMaxFrames)
        os_unfair_lock_unlock(&lock)
    }

    deinit {
        os_unfair_lock_lock(&lock)
        deallocateBuffersLocked()
        os_unfair_lock_unlock(&lock)
    }

    public func setAutoBypassHandler(_ handler: (@Sendable (String, String) -> Void)?) {
        os_unfair_lock_lock(&lock)
        onSlotAutoBypassed = handler
        os_unfair_lock_unlock(&lock)
    }

    public func configure(sampleRate: Int, channels: Int, maxFrames: Int = 1_024) {
        let clampedChannels = max(1, min(Self.maxSupportedChannels, channels))
        let clampedFrames = max(Self.defaultMaxFrames, maxFrames)
        let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(max(8_000, sampleRate)),
            channels: AVAudioChannelCount(clampedChannels)
        )

        os_unfair_lock_lock(&lock)
        sampleRateHz = max(8_000, sampleRate)
        channelCount = clampedChannels
        if clampedFrames > allocatedFrames || dryBuffers.count != clampedChannels {
            allocateBuffersLocked(channels: clampedChannels, maxFrames: clampedFrames)
        }
        let currentSlots = slots
        os_unfair_lock_unlock(&lock)

        if let format {
            for slot in currentSlots {
                allocateRenderResources(for: slot.audioUnit, format: format, maxFrames: UInt32(clampedFrames))
            }
        }
    }

    public func updateChain(audioUnits: [AVAudioUnit], stageGains: [Float], pluginIDs: [String] = []) {
        let newSlots: [Slot] = audioUnits.enumerated().map { index, unit in
            let gain = index < stageGains.count ? stageGains[index] : 1.0
            let pluginID = index < pluginIDs.count ? pluginIDs[index] : "\(trackKey)-slot-\(index)"
            return Slot(pluginID: pluginID, audioUnit: unit, stageGain: max(0.0, min(4.0, gain)))
        }

        os_unfair_lock_lock(&lock)
        let rate = sampleRateHz
        let channels = channelCount
        let maxFrames = max(Self.defaultMaxFrames, allocatedFrames)
        os_unfair_lock_unlock(&lock)

        if let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(rate),
            channels: AVAudioChannelCount(channels)
        ) {
            for slot in newSlots {
                allocateRenderResources(for: slot.audioUnit, format: format, maxFrames: UInt32(maxFrames))
            }
        }

        os_unfair_lock_lock(&lock)
        slots = newSlots
        os_unfair_lock_unlock(&lock)
    }

    public func clear() {
        os_unfair_lock_lock(&lock)
        slots = []
        lastRMS = 0.0
        lastPeak = 0.0
        os_unfair_lock_unlock(&lock)
    }

    public func meterReading() -> MeterReading {
        os_unfair_lock_lock(&lock)
        let reading = MeterReading(
            rms: lastRMS,
            peak: lastPeak,
            activePluginCount: slots.filter { !$0.bypassed }.count,
            sampleRateHz: sampleRateHz,
            bufferFrames: lastFrameCount
        )
        os_unfair_lock_unlock(&lock)
        return reading
    }

    /// Processes non-interleaved Int16-scaled Float32 channel buffers in place.
    /// Zero heap allocations occur during normal steady-state execution.
    public func processInPlace(
        channels channelPointers: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount incomingChannels: Int,
        frameCount: Int
    ) {
        guard incomingChannels > 0, frameCount > 0 else { return }

        guard os_unfair_lock_trylock(&lock) else {
            // Never stall the real-time audio thread waiting on a config swap.
            return
        }

        let safeChannels = min(incomingChannels, dryBuffers.count)
        let safeFrames = min(frameCount, allocatedFrames)
        lastFrameCount = frameCount

        guard safeChannels > 0, safeFrames > 0 else {
            os_unfair_lock_unlock(&lock)
            return
        }

        // Fast path: empty/all-bypassed chain still computes metering without touching samples.
        var hasActiveSlot = false
        for slot in slots where !slot.bypassed {
            hasActiveSlot = true
            break
        }

        if !hasActiveSlot {
            let (rms, peak) = computeLevels(from: channelPointers, channels: safeChannels, frames: safeFrames, scale: Self.int16ToUnit)
            lastRMS = rms
            lastPeak = peak
            os_unfair_lock_unlock(&lock)
            return
        }

        // Step 1: normalize Int16-range Float32 [-32768, 32767] -> [-1.0, 1.0] into dryBuffers.
        for ch in 0..<safeChannels {
            let src = channelPointers[ch]
            let dst = dryBuffers[ch]
            for i in 0..<safeFrames {
                dst[i] = src[i] * Self.int16ToUnit
            }
        }

        guard let rawInABL = inputABLStorage, let rawOutABL = outputABLStorage else {
            os_unfair_lock_unlock(&lock)
            return
        }

        let inABL = rawInABL.assumingMemoryBound(to: AudioBufferList.self)
        let outABL = rawOutABL.assumingMemoryBound(to: AudioBufferList.self)

        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = 0
        timestamp.mFlags = .sampleTimeValid

        var autoBypassedID: String?
        let bypassHandler = onSlotAutoBypassed

        // Step 2: run each active AU slot sequentially with auto-bypass on failure.
        for index in slots.indices where !slots[index].bypassed {
            let slot = slots[index]
            let gain = slot.stageGain

            configureAudioBufferList(inABL, buffers: dryBuffers, channels: safeChannels, frames: safeFrames)
            configureAudioBufferList(outABL, buffers: wetBuffers, channels: safeChannels, frames: safeFrames)

            var actionFlags: AudioUnitRenderActionFlags = []
            let status = slot.renderBlock(
                &actionFlags,
                &timestamp,
                AVAudioFrameCount(safeFrames),
                0,
                outABL,
                { _, _, frameCount, _, inData -> OSStatus in
                    let dstList = UnsafeMutableAudioBufferListPointer(inData)
                    let srcList = UnsafeMutableAudioBufferListPointer(inABL)
                    let count = min(dstList.count, srcList.count)
                    for ch in 0..<count {
                        let byteCount = Int(frameCount) * MemoryLayout<Float>.size
                        if let dst = dstList[ch].mData, let src = srcList[ch].mData {
                            let dstCap = dstList[ch].mDataByteSize > 0 ? Int(dstList[ch].mDataByteSize) : byteCount
                            let copyBytes = min(byteCount, Int(srcList[ch].mDataByteSize), dstCap)
                            memcpy(dst, src, copyBytes)
                            dstList[ch].mDataByteSize = UInt32(copyBytes)
                        }
                    }
                    return noErr
                }
            )

            if status == noErr {
                for ch in 0..<safeChannels {
                    let src = wetBuffers[ch]
                    let dst = dryBuffers[ch]
                    for i in 0..<safeFrames {
                        dst[i] = max(-1.0, min(1.0, src[i] * gain))
                    }
                }
            } else {
                // Auto-bypass failing slot so dry voice passes uninterrupted.
                slots[index].bypassed = true
                autoBypassedID = slot.pluginID
            }
        }

        // Step 3: compute post-chain RMS/peak & scale normalized [-1, 1] -> [-32768, 32767] back in place.
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        for ch in 0..<safeChannels {
            let src = dryBuffers[ch]
            let dst = channelPointers[ch]
            for i in 0..<safeFrames {
                let sample = max(-1.0, min(1.0, src[i]))
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample)
                dst[i] = sample * Self.unitToInt16
            }
        }
        let totalSamples = max(1, safeChannels * safeFrames)
        lastRMS = Float((sumSquares / Double(totalSamples)).squareRoot())
        lastPeak = peak

        let key = trackKey
        os_unfair_lock_unlock(&lock)

        if let pluginID = autoBypassedID, let bypassHandler {
            bypassHandler(key, pluginID)
        }
    }

    // MARK: - Private helpers

    private func allocateRenderResources(for audioUnit: AVAudioUnit, format: AVAudioFormat, maxFrames: UInt32) {
        let au = audioUnit.auAudioUnit
        guard !au.renderResourcesAllocated else { return }
        au.maximumFramesToRender = maxFrames
        if au.inputBusses.count > 0 {
            try? au.inputBusses[0].setFormat(format)
        }
        if au.outputBusses.count > 0 {
            try? au.outputBusses[0].setFormat(format)
        }
        try? au.allocateRenderResources()
    }

    private func allocateBuffersLocked(channels: Int, maxFrames: Int) {
        deallocateBuffersLocked()
        dryBuffers = (0..<channels).map { _ in
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            ptr.initialize(repeating: 0, count: maxFrames)
            return ptr
        }
        wetBuffers = (0..<channels).map { _ in
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            ptr.initialize(repeating: 0, count: maxFrames)
            return ptr
        }
        let byteSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        inputABLByteSize = byteSize
        outputABLByteSize = byteSize
        inputABLStorage = UnsafeMutableRawPointer.allocate(byteCount: byteSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        outputABLStorage = UnsafeMutableRawPointer.allocate(byteCount: byteSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        allocatedFrames = maxFrames
    }

    private func deallocateBuffersLocked() {
        for ptr in dryBuffers {
            ptr.deinitialize(count: allocatedFrames)
            ptr.deallocate()
        }
        for ptr in wetBuffers {
            ptr.deinitialize(count: allocatedFrames)
            ptr.deallocate()
        }
        dryBuffers.removeAll()
        wetBuffers.removeAll()
        inputABLStorage?.deallocate()
        outputABLStorage?.deallocate()
        inputABLStorage = nil
        outputABLStorage = nil
        inputABLByteSize = 0
        outputABLByteSize = 0
        allocatedFrames = 0
    }

    private func configureAudioBufferList(
        _ list: UnsafeMutablePointer<AudioBufferList>,
        buffers: [UnsafeMutablePointer<Float>],
        channels: Int,
        frames: Int
    ) {
        list.pointee.mNumberBuffers = UInt32(channels)
        let ablPointer = UnsafeMutableAudioBufferListPointer(list)
        let bytes = UInt32(frames * MemoryLayout<Float>.size)
        for ch in 0..<channels {
            ablPointer[ch] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytes,
                mData: UnsafeMutableRawPointer(buffers[ch])
            )
        }
    }

    private func computeLevels(
        from channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channels count: Int,
        frames: Int,
        scale: Float
    ) -> (Float, Float) {
        var sumSquares: Double = 0.0
        var peak: Float = 0.0
        for ch in 0..<count {
            let src = channels[ch]
            for i in 0..<frames {
                let sample = max(-1.0, min(1.0, src[i] * scale))
                let absSample = abs(sample)
                if absSample > peak { peak = absSample }
                sumSquares += Double(sample * sample)
            }
        }
        let total = max(1, count * frames)
        return (Float((sumSquares / Double(total)).squareRoot()), peak)
    }
}
