import AVFoundation
import Foundation
import MumboCore

/// Real-time safe, lock-free AudioUnit / AUv3 DSP chain running inside LiveKit's audio processing callbacks.
///
/// Key contract: LiveKit's `LKAudioBuffer.rawBuffer(forChannel:)` provides non-interleaved Float32
/// samples scaled to the Int16 range `[-32768.0, 32767.0]`, NOT normalized `[-1.0, 1.0]`.
/// This chain normalizes before invoking each `AUAudioUnit.renderBlock`, sanitizes NaN / ±Inf,
/// blends dry/wet `mix`, clamps the output to `[-1.0, 1.0]`, and scales back to `[-32768.0, 32767.0]`.
///
/// Real-time thread guarantees (`processInPlace`, `processInterleavedInPlace`, `processToMonitorScratch`):
/// - Zero `NSLock` / zero `os_unfair_lock` / zero blocking synchronization.
/// - Zero heap allocation and zero per-frame closure creation.
/// - Zero Swift closure invocation, string interpolation, or ObjC boxing on the audio thread.
/// - Hazard-pointer snapshot reclamation performed exclusively on the control thread.
public final class MumboAudioUnitDSPChain: @unchecked Sendable {
    public struct MeterReading: Equatable, Sendable {
        public let rms: Float
        public let peak: Float
        public let activePluginCount: Int
        public let sampleRateHz: Int
        public let bufferFrames: Int

        public init(
            rms: Float,
            peak: Float,
            activePluginCount: Int,
            sampleRateHz: Int,
            bufferFrames: Int
        ) {
            self.rms = rms
            self.peak = peak
            self.activePluginCount = activePluginCount
            self.sampleRateHz = sampleRateHz
            self.bufferFrames = bufferFrames
        }
    }

    private struct NegotiatedFormat: Equatable {
        let sampleRateHz: Int
        let channels: Int
        let maxFrames: Int
    }

    /// Immutable per-slot descriptor inside a published `Snapshot`.
    /// Atomic flags live in pre-allocated raw storage so the audio thread never locks or allocates.
    private final class SlotState {
        let pluginID: String
        let audioUnit: AVAudioUnit
        let renderBlock: AURenderBlock
        let stageGain: Float
        let mix: Float
        let initiallyBypassed: Bool

        /// 0 = healthy, 1 = auto-bypassed (pending notification), 2 = notified to control thread.
        let autoBypassFlag: UnsafeMutablePointer<Int32>
        /// Consecutive non-finite output blocks observed on this slot.
        let consecutiveNonFinite: UnsafeMutablePointer<Int32>

        init(
            pluginID: String,
            audioUnit: AVAudioUnit,
            stageGain: Float,
            mix: Float,
            bypassed: Bool
        ) {
            self.pluginID = pluginID
            self.audioUnit = audioUnit
            self.renderBlock = audioUnit.auAudioUnit.renderBlock
            self.stageGain = MumboAudioRackConfig.sanitizeGain(stageGain)
            self.mix = MumboAudioRackConfig.sanitizeMix(mix)
            self.initiallyBypassed = bypassed

            autoBypassFlag = .allocate(capacity: 1)
            autoBypassFlag.initialize(to: 0)
            consecutiveNonFinite = .allocate(capacity: 1)
            consecutiveNonFinite.initialize(to: 0)
        }

        deinit {
            autoBypassFlag.deinitialize(count: 1)
            autoBypassFlag.deallocate()
            consecutiveNonFinite.deinitialize(count: 1)
            consecutiveNonFinite.deallocate()
        }

        @inline(__always)
        var isEffectivelyBypassed: Bool {
            initiallyBypassed || MumboLockFreeAtomics.loadInt32(autoBypassFlag) != 0
        }
    }

    private final class Snapshot {
        let slots: [SlotState]
        let configuredChannels: Int
        let hasActiveCandidate: Bool

        init(slots: [SlotState], configuredChannels: Int) {
            self.slots = slots
            self.configuredChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, configuredChannels))
            var active = false
            for slot in slots where !slot.initiallyBypassed {
                active = true
                break
            }
            self.hasActiveCandidate = active
        }
    }

    /// Fixed pre-allocated scratch buffers owned once for the lifetime of the chain.
    /// Oversized callbacks are processed in chunks of `capacityFrames` with zero heap allocation.
    private final class ScratchBuffers {
        let maxChannels: Int
        let capacityFrames: Int
        let dryChannelPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
        let wetChannelPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
        let inputABL: UnsafeMutablePointer<AudioBufferList>
        let outputABL: UnsafeMutablePointer<AudioBufferList>
        let inputABLByteSize: Int
        let outputABLByteSize: Int
        let pullInputBlock: AURenderPullInputBlock
        let inUseFlag: UnsafeMutablePointer<Int32>

        init(maxChannels: Int, capacityFrames: Int) {
            self.maxChannels = maxChannels
            self.capacityFrames = capacityFrames

            dryChannelPtrs = .allocate(capacity: maxChannels)
            wetChannelPtrs = .allocate(capacity: maxChannels)
            for ch in 0..<maxChannels {
                let dry = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames)
                dry.initialize(repeating: 0, count: capacityFrames)
                dryChannelPtrs.advanced(by: ch).initialize(to: dry)

                let wet = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames)
                wet.initialize(repeating: 0, count: capacityFrames)
                wetChannelPtrs.advanced(by: ch).initialize(to: wet)
            }

            let ablBytes = MemoryLayout<AudioBufferList>.size + max(0, maxChannels - 1) * MemoryLayout<AudioBuffer>.size
            inputABLByteSize = ablBytes
            outputABLByteSize = ablBytes

            let rawIn = UnsafeMutableRawPointer.allocate(
                byteCount: ablBytes,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            let rawOut = UnsafeMutableRawPointer.allocate(
                byteCount: ablBytes,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            rawIn.initializeMemory(as: UInt8.self, repeating: 0, count: ablBytes)
            rawOut.initializeMemory(as: UInt8.self, repeating: 0, count: ablBytes)
            inputABL = rawIn.assumingMemoryBound(to: AudioBufferList.self)
            outputABL = rawOut.assumingMemoryBound(to: AudioBufferList.self)

            inUseFlag = .allocate(capacity: 1)
            inUseFlag.initialize(to: 0)

            // Pre-build AURenderPullInputBlock ONCE (captures only raw pointer, zero per-frame closure alloc).
            let capturedInABL = inputABL
            pullInputBlock = { _, _, frameCount, _, inData -> OSStatus in
                let dstList = UnsafeMutableAudioBufferListPointer(inData)
                let srcList = UnsafeMutableAudioBufferListPointer(capturedInABL)
                let count = min(dstList.count, srcList.count)
                let requestedBytes = Int(frameCount) * MemoryLayout<Float>.size
                for ch in 0..<count {
                    if let dst = dstList[ch].mData, let src = srcList[ch].mData {
                        let dstCap = dstList[ch].mDataByteSize > 0 ? Int(dstList[ch].mDataByteSize) : requestedBytes
                        let copyBytes = min(requestedBytes, Int(srcList[ch].mDataByteSize), dstCap)
                        if copyBytes > 0 {
                            memcpy(dst, src, copyBytes)
                        }
                        dstList[ch].mDataByteSize = UInt32(copyBytes)
                    }
                }
                return noErr
            }
        }

        deinit {
            for ch in 0..<maxChannels {
                let dry = dryChannelPtrs[ch]
                dry.deinitialize(count: capacityFrames)
                dry.deallocate()

                let wet = wetChannelPtrs[ch]
                wet.deinitialize(count: capacityFrames)
                wet.deallocate()
            }
            dryChannelPtrs.deinitialize(count: maxChannels)
            dryChannelPtrs.deallocate()
            wetChannelPtrs.deinitialize(count: maxChannels)
            wetChannelPtrs.deallocate()

            UnsafeMutableRawPointer(inputABL).deallocate()
            UnsafeMutableRawPointer(outputABL).deallocate()

            inUseFlag.deinitialize(count: 1)
            inUseFlag.deallocate()
        }

        @inline(__always)
        func configureABLs(channels: Int, frames: Int) {
            let bytes = UInt32(frames * MemoryLayout<Float>.size)

            inputABL.pointee.mNumberBuffers = UInt32(channels)
            let inPtr = UnsafeMutableAudioBufferListPointer(inputABL)
            for ch in 0..<channels {
                inPtr[ch] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: bytes,
                    mData: UnsafeMutableRawPointer(dryChannelPtrs[ch])
                )
            }

            outputABL.pointee.mNumberBuffers = UInt32(channels)
            let outPtr = UnsafeMutableAudioBufferListPointer(outputABL)
            for ch in 0..<channels {
                outPtr[ch] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: bytes,
                    mData: UnsafeMutableRawPointer(wetChannelPtrs[ch])
                )
            }
        }
    }

    private static let fixedScratchFrames = 4_096
    private static let nonFiniteAutoBypassThreshold: Int32 = 3

    private let trackKey: String
    private let snapshotSlot: MumboLockFreeSnapshotSlot<Snapshot>
    private let scratch: ScratchBuffers
    private let meterStorage = MumboAtomicMeterStorage()
    private let dirtyAutoBypassFlag: UnsafeMutablePointer<Int32>

    // Control-thread state only (NEVER touched from audio callbacks).
    private let controlLock = NSLock()
    private var sampleRateHz: Int = 48_000
    private var channelCount: Int = 1
    private var negotiatedMaxFrames: Int = 1_024
    private var negotiatedFormatsByUnit: [ObjectIdentifier: NegotiatedFormat] = [:]
    private var onSlotAutoBypassed: (@Sendable (String, String) -> Void)?

    public init(trackKey: String) {
        self.trackKey = trackKey
        snapshotSlot = MumboLockFreeSnapshotSlot(initial: Snapshot(slots: [], configuredChannels: 1))
        scratch = ScratchBuffers(
            maxChannels: MumboAudioDSPHelpers.maxSupportedChannels,
            capacityFrames: Self.fixedScratchFrames
        )
        dirtyAutoBypassFlag = .allocate(capacity: 1)
        dirtyAutoBypassFlag.initialize(to: 0)
    }

    deinit {
        dirtyAutoBypassFlag.deinitialize(count: 1)
        dirtyAutoBypassFlag.deallocate()
    }

    // MARK: - Control Thread API

    public func setAutoBypassHandler(_ handler: (@Sendable (String, String) -> Void)?) {
        controlLock.lock()
        onSlotAutoBypassed = handler
        controlLock.unlock()
    }

    public func configure(sampleRate: Int, channels: Int, maxFrames: Int = 1_024) {
        let clampedRate = max(8_000, sampleRate)
        let clampedChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, channels))
        let clampedFrames = max(128, min(Self.fixedScratchFrames, maxFrames))

        controlLock.lock()
        let changed = (clampedRate != sampleRateHz || clampedChannels != channelCount || clampedFrames > negotiatedMaxFrames)
        sampleRateHz = clampedRate
        channelCount = clampedChannels
        negotiatedMaxFrames = max(negotiatedMaxFrames, clampedFrames)
        meterStorage.updateSampleRate(clampedRate)

        guard changed, let current = snapshotSlot.currentSnapshot() else {
            controlLock.unlock()
            return
        }
        let targetFormat = NegotiatedFormat(
            sampleRateHz: clampedRate,
            channels: clampedChannels,
            maxFrames: negotiatedMaxFrames
        )
        let activeUnits = current.slots.map(\.audioUnit)
        let rebuiltSlots = current.slots.map { slot in
            SlotState(
                pluginID: slot.pluginID,
                audioUnit: slot.audioUnit,
                stageGain: slot.stageGain,
                mix: slot.mix,
                bypassed: slot.isEffectivelyBypassed
            )
        }
        controlLock.unlock()

        if let avFormat = AVAudioFormat(
            standardFormatWithSampleRate: Double(targetFormat.sampleRateHz),
            channels: AVAudioChannelCount(targetFormat.channels)
        ) {
            for unit in activeUnits {
                allocateRenderResourcesIfNeeded(for: unit, format: avFormat, target: targetFormat)
            }
        }

        let newSnapshot = Snapshot(slots: rebuiltSlots, configuredChannels: targetFormat.channels)
        snapshotSlot.publish(newSnapshot)
        updateActiveCountFromSnapshot(newSnapshot)
    }

    public func updateChain(
        audioUnits: [AVAudioUnit],
        stageGains: [Float],
        pluginIDs: [String] = [],
        mixes: [Float] = []
    ) {
        controlLock.lock()
        let targetFormat = NegotiatedFormat(
            sampleRateHz: sampleRateHz,
            channels: channelCount,
            maxFrames: max(1_024, negotiatedMaxFrames)
        )
        let activeIDs = Set(audioUnits.map(ObjectIdentifier.init))
        negotiatedFormatsByUnit = negotiatedFormatsByUnit.filter { activeIDs.contains($0.key) }
        controlLock.unlock()

        if let avFormat = AVAudioFormat(
            standardFormatWithSampleRate: Double(targetFormat.sampleRateHz),
            channels: AVAudioChannelCount(targetFormat.channels)
        ) {
            for unit in audioUnits {
                allocateRenderResourcesIfNeeded(for: unit, format: avFormat, target: targetFormat)
            }
        }

        let slotStates: [SlotState] = audioUnits.enumerated().map { index, unit in
            let gain = index < stageGains.count ? stageGains[index] : 1.0
            let mix = index < mixes.count ? mixes[index] : 1.0
            let pluginID = index < pluginIDs.count ? pluginIDs[index] : "\(trackKey)-slot-\(index)"
            return SlotState(pluginID: pluginID, audioUnit: unit, stageGain: gain, mix: mix, bypassed: false)
        }

        let snapshot = Snapshot(slots: slotStates, configuredChannels: targetFormat.channels)
        snapshotSlot.publish(snapshot)
        updateActiveCountFromSnapshot(snapshot)
    }

    public func clear() {
        controlLock.lock()
        let channels = channelCount
        negotiatedFormatsByUnit.removeAll()
        controlLock.unlock()

        snapshotSlot.publish(Snapshot(slots: [], configuredChannels: channels))
        meterStorage.resetLevels()
        meterStorage.updateActivePlugins(0)
        MumboLockFreeAtomics.storeInt32(0, to: dirtyAutoBypassFlag)
    }

    /// Control-thread API: reclaims retired snapshots no longer referenced by any audio callback.
    @discardableResult
    public func reclaimRetiredSnapshots() -> Int {
        snapshotSlot.reclaimRetired()
    }

    /// Control-thread API: collects any slots atomically flagged as auto-bypassed by the audio thread
    /// and invokes `onSlotAutoBypassed` safely OFF the audio thread.
    @discardableResult
    public func drainAutoBypassEvents() -> [String] {
        guard MumboLockFreeAtomics.exchangeInt32(0, at: dirtyAutoBypassFlag) != 0 else {
            return []
        }

        var newlyBypassed: [String] = []
        snapshotSlot.withCurrentSnapshot { snapshot in
            guard let snapshot else { return }
            var remainingActive = 0
            for slot in snapshot.slots {
                if MumboLockFreeAtomics.compareAndSwapInt32(old: 1, new: 2, at: slot.autoBypassFlag) {
                    newlyBypassed.append(slot.pluginID)
                }
                if !slot.isEffectivelyBypassed {
                    remainingActive += 1
                }
            }
            meterStorage.updateActivePlugins(remainingActive)
        }

        guard !newlyBypassed.isEmpty else { return [] }
        controlLock.lock()
        let handler = onSlotAutoBypassed
        controlLock.unlock()
        if let handler {
            for pluginID in newlyBypassed {
                handler(trackKey, pluginID)
            }
        }
        return newlyBypassed
    }

    public func meterReading() -> MeterReading {
        drainAutoBypassEvents()
        let snap = meterStorage.snapshot()
        return MeterReading(
            rms: snap.rms,
            peak: snap.peak,
            activePluginCount: snap.activePlugins,
            sampleRateHz: snap.sampleRateHz,
            bufferFrames: snap.bufferFrames
        )
    }

    // MARK: - Real-Time Audio Thread API (ZERO locks, ZERO heap allocs, ZERO closures)

    /// Processes non-interleaved Int16-scaled Float32 channel buffers in place.
    public func processInPlace(
        channels channelPointers: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount incomingChannels: Int,
        frameCount: Int
    ) {
        guard incomingChannels > 0, frameCount > 0 else { return }
        guard MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: scratch.inUseFlag) else {
            return
        }
        defer {
            MumboLockFreeAtomics.storeInt32(0, to: scratch.inUseFlag)
        }

        let safeIncomingChannels = min(incomingChannels, MumboAudioDSPHelpers.maxSupportedChannels)
        snapshotSlot.withCurrentSnapshot { snapshot in
            guard let snapshot else { return }

            if !snapshot.hasActiveCandidate {
                let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                    from: channelPointers,
                    channelCount: safeIncomingChannels,
                    frameOffset: 0,
                    frameCount: frameCount,
                    scale: MumboAudioDSPHelpers.int16ToUnit
                )
                meterStorage.updateFromAudioThread(
                    rms: levels.rms,
                    peak: levels.peak,
                    frameCount: frameCount,
                    activePlugins: 0
                )
                return
            }

            let processChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, snapshot.configuredChannels))
            var offset = 0
            var overallPeak: Float = 0.0
            var weightedSumSquares: Double = 0.0
            var lastActiveCount = 0

            while offset < frameCount {
                let chunkFrames = min(scratch.capacityFrames, frameCount - offset)
                MumboAudioDSPHelpers.normalizeNonInterleaved(
                    source: channelPointers,
                    sourceChannels: safeIncomingChannels,
                    destination: scratch.dryChannelPtrs,
                    destinationChannels: processChannels,
                    frameOffset: offset,
                    frameCount: chunkFrames
                )

                lastActiveCount = runSlots(snapshot: snapshot, channels: processChannels, frames: chunkFrames)

                let levels = MumboAudioDSPHelpers.denormalizeNonInterleaved(
                    source: scratch.dryChannelPtrs,
                    sourceChannels: processChannels,
                    destination: channelPointers,
                    destinationChannels: safeIncomingChannels,
                    frameOffset: offset,
                    frameCount: chunkFrames
                )
                if levels.peak > overallPeak { overallPeak = levels.peak }
                let chunkSamples = Double(max(1, safeIncomingChannels * chunkFrames))
                weightedSumSquares += Double(levels.rms * levels.rms) * chunkSamples
                offset += chunkFrames
            }

            let totalSamples = Double(max(1, safeIncomingChannels * frameCount))
            meterStorage.updateFromAudioThread(
                rms: Float((weightedSumSquares / totalSamples).squareRoot()),
                peak: overallPeak,
                frameCount: frameCount,
                activePlugins: lastActiveCount
            )
        }
    }

    /// Processes interleaved Int16-scaled Float32 samples in place (de-interleave -> DSP -> re-interleave).
    public func processInterleavedInPlace(
        interleaved: UnsafeMutablePointer<Float>,
        channelCount incomingChannels: Int,
        frameCount: Int
    ) {
        guard incomingChannels > 0, frameCount > 0 else { return }
        guard MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: scratch.inUseFlag) else {
            return
        }
        defer {
            MumboLockFreeAtomics.storeInt32(0, to: scratch.inUseFlag)
        }

        let safeIncomingChannels = min(incomingChannels, MumboAudioDSPHelpers.maxSupportedChannels)
        snapshotSlot.withCurrentSnapshot { snapshot in
            guard let snapshot else { return }

            if !snapshot.hasActiveCandidate {
                let levels = MumboAudioDSPHelpers.computeLevelsInterleaved(
                    from: interleaved,
                    channelCount: safeIncomingChannels,
                    frameOffset: 0,
                    frameCount: frameCount,
                    scale: MumboAudioDSPHelpers.int16ToUnit
                )
                meterStorage.updateFromAudioThread(
                    rms: levels.rms,
                    peak: levels.peak,
                    frameCount: frameCount,
                    activePlugins: 0
                )
                return
            }

            let processChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, snapshot.configuredChannels))
            var offset = 0
            var overallPeak: Float = 0.0
            var weightedSumSquares: Double = 0.0
            var lastActiveCount = 0

            while offset < frameCount {
                let chunkFrames = min(scratch.capacityFrames, frameCount - offset)
                MumboAudioDSPHelpers.deinterleaveAndNormalize(
                    interleaved: interleaved,
                    sourceChannels: safeIncomingChannels,
                    destination: scratch.dryChannelPtrs,
                    destinationChannels: processChannels,
                    frameOffset: offset,
                    frameCount: chunkFrames
                )

                lastActiveCount = runSlots(snapshot: snapshot, channels: processChannels, frames: chunkFrames)

                let levels = MumboAudioDSPHelpers.denormalizeAndInterleave(
                    source: scratch.dryChannelPtrs,
                    sourceChannels: processChannels,
                    interleaved: interleaved,
                    destinationChannels: safeIncomingChannels,
                    frameOffset: offset,
                    frameCount: chunkFrames
                )
                if levels.peak > overallPeak { overallPeak = levels.peak }
                let chunkSamples = Double(max(1, safeIncomingChannels * chunkFrames))
                weightedSumSquares += Double(levels.rms * levels.rms) * chunkSamples
                offset += chunkFrames
            }

            let totalSamples = Double(max(1, safeIncomingChannels * frameCount))
            meterStorage.updateFromAudioThread(
                rms: Float((weightedSumSquares / totalSamples).squareRoot()),
                peak: overallPeak,
                frameCount: frameCount,
                activePlugins: lastActiveCount
            )
        }
    }

    /// Processes a read-only copy of `input` into internal monitor scratch buffers (used by `sidetone`
    /// so local monitor plugins update metering and optionally feed `monitorRingBuffer` without ever
    /// mutating the uplink capture buffer).
    public func processToMonitorScratch(
        channels channelPointers: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount incomingChannels: Int,
        frameCount: Int,
        sendGain: Float = 1.0,
        monitorRingBuffer: MumboLockFreePCMRingBuffer? = nil
    ) {
        guard incomingChannels > 0, frameCount > 0 else { return }
        guard MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: scratch.inUseFlag) else {
            return
        }
        defer {
            MumboLockFreeAtomics.storeInt32(0, to: scratch.inUseFlag)
        }

        let safeGain = MumboAudioRackConfig.sanitizeSendGain(sendGain)
        let safeIncomingChannels = min(incomingChannels, MumboAudioDSPHelpers.maxSupportedChannels)
        snapshotSlot.withCurrentSnapshot { snapshot in
            guard let snapshot else { return }
            let processChannels = max(1, min(MumboAudioDSPHelpers.maxSupportedChannels, snapshot.configuredChannels))
            var offset = 0
            var overallPeak: Float = 0.0
            var weightedSumSquares: Double = 0.0
            var lastActiveCount = 0

            while offset < frameCount {
                let chunkFrames = min(scratch.capacityFrames, frameCount - offset)
                MumboAudioDSPHelpers.normalizeNonInterleaved(
                    source: channelPointers,
                    sourceChannels: safeIncomingChannels,
                    destination: scratch.dryChannelPtrs,
                    destinationChannels: processChannels,
                    frameOffset: offset,
                    frameCount: chunkFrames
                )

                if abs(safeGain - 1.0) > 0.0001 {
                    for ch in 0..<processChannels {
                        let buf = scratch.dryChannelPtrs[ch]
                        for i in 0..<chunkFrames {
                            buf[i] = MumboAudioDSPHelpers.sanitizeUnitSample(buf[i] * safeGain)
                        }
                    }
                }

                if snapshot.hasActiveCandidate {
                    lastActiveCount = runSlots(snapshot: snapshot, channels: processChannels, frames: chunkFrames)
                }

                monitorRingBuffer?.writeNonInterleaved(
                    channels: scratch.dryChannelPtrs,
                    channelCount: processChannels,
                    frameCount: chunkFrames
                )

                let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                    from: scratch.dryChannelPtrs,
                    channelCount: processChannels,
                    frameOffset: 0,
                    frameCount: chunkFrames,
                    scale: 1.0
                )
                if levels.peak > overallPeak { overallPeak = levels.peak }
                let chunkSamples = Double(max(1, processChannels * chunkFrames))
                weightedSumSquares += Double(levels.rms * levels.rms) * chunkSamples
                offset += chunkFrames
            }

            let totalSamples = Double(max(1, processChannels * frameCount))
            meterStorage.updateFromAudioThread(
                rms: Float((weightedSumSquares / totalSamples).squareRoot()),
                peak: overallPeak,
                frameCount: frameCount,
                activePlugins: lastActiveCount
            )
        }
    }

    // MARK: - Private Audio Thread Slot Runner

    private func runSlots(snapshot: Snapshot, channels: Int, frames: Int) -> Int {
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = 0
        timestamp.mFlags = .sampleTimeValid

        var activeCount = 0

        for slot in snapshot.slots {
            if slot.isEffectivelyBypassed {
                continue
            }
            if slot.mix <= 0.0001 {
                activeCount += 1
                continue
            }

            scratch.configureABLs(channels: channels, frames: frames)

            var actionFlags: AudioUnitRenderActionFlags = []
            let status = slot.renderBlock(
                &actionFlags,
                &timestamp,
                AVAudioFrameCount(frames),
                0,
                scratch.outputABL,
                scratch.pullInputBlock
            )

            if status != noErr {
                if MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: slot.autoBypassFlag) {
                    MumboLockFreeAtomics.incrementInt32(dirtyAutoBypassFlag)
                }
                continue
            }

            var sawNonFinite = false
            for ch in 0..<channels {
                if MumboAudioDSPHelpers.hasNonFiniteSample(scratch.wetChannelPtrs[ch], count: frames) {
                    sawNonFinite = true
                    break
                }
            }

            if sawNonFinite {
                // Keep dry audio intact rather than leaking NaN/Inf downstream.
                let errors = MumboLockFreeAtomics.incrementInt32(slot.consecutiveNonFinite)
                if errors >= Self.nonFiniteAutoBypassThreshold {
                    if MumboLockFreeAtomics.compareAndSwapInt32(old: 0, new: 1, at: slot.autoBypassFlag) {
                        MumboLockFreeAtomics.incrementInt32(dirtyAutoBypassFlag)
                    }
                }
                continue
            }

            MumboLockFreeAtomics.storeInt32(0, to: slot.consecutiveNonFinite)

            let gain = slot.stageGain
            let mix = slot.mix
            for ch in 0..<channels {
                let dry = scratch.dryChannelPtrs[ch]
                let wet = scratch.wetChannelPtrs[ch]
                if mix >= 0.9999 {
                    for i in 0..<frames {
                        dry[i] = MumboAudioDSPHelpers.sanitizeUnitSample(wet[i] * gain)
                    }
                } else {
                    for i in 0..<frames {
                        dry[i] = MumboAudioDSPHelpers.blendDryWet(
                            dry: dry[i],
                            wet: wet[i],
                            stageGain: gain,
                            mix: mix
                        )
                    }
                }
            }
            activeCount += 1
        }

        return activeCount
    }

    // MARK: - Private Control Thread Helpers

    private func allocateRenderResourcesIfNeeded(
        for audioUnit: AVAudioUnit,
        format: AVAudioFormat,
        target: NegotiatedFormat
    ) {
        let unitKey = ObjectIdentifier(audioUnit)
        let au = audioUnit.auAudioUnit

        controlLock.lock()
        let cached = negotiatedFormatsByUnit[unitKey]
        controlLock.unlock()

        if cached == target && au.renderResourcesAllocated {
            return
        }

        if au.renderResourcesAllocated {
            au.deallocateRenderResources()
        }
        au.maximumFramesToRender = UInt32(target.maxFrames)
        if au.inputBusses.count > 0 {
            try? au.inputBusses[0].setFormat(format)
        }
        if au.outputBusses.count > 0 {
            try? au.outputBusses[0].setFormat(format)
        }
        do {
            try au.allocateRenderResources()
            controlLock.lock()
            negotiatedFormatsByUnit[unitKey] = target
            controlLock.unlock()
        } catch {
            controlLock.lock()
            negotiatedFormatsByUnit.removeValue(forKey: unitKey)
            controlLock.unlock()
        }
    }

    private func updateActiveCountFromSnapshot(_ snapshot: Snapshot) {
        var count = 0
        for slot in snapshot.slots where !slot.isEffectivelyBypassed {
            count += 1
        }
        meterStorage.updateActivePlugins(count)
    }
}
