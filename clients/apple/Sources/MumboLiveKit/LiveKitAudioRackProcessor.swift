import AVFoundation
import Foundation
import LiveKit
import MumboCore
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

/// Dedicated local playback sink for processed `sidetone` (`MON`) audio.
/// Pulls frames from `MumboLockFreePCMRingBuffer` inside an `AVAudioSourceNode` render callback
/// with zero locks, zero heap allocation, and zero mutation of the uplink capture buffer.
private final class MumboLocalSidetonePlayer: @unchecked Sendable {
    private let ringBuffer: MumboLockFreePCMRingBuffer
    private let controlLock = NSLock()
    private let renderChannelPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let sentinel: UnsafeMutablePointer<Float>
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configuredRate: Int = 0
    private var configuredChannels: Int = 0
    private var failedRate: Int = 0
    private var failedChannels: Int = 0
    #if os(macOS)
    private var configuredPreferredOutputUID: String?
    private var configuredOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var failedPreferredOutputUID: String?
    private var failedOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var hasAppliedCustomChannelMap: Bool = false
    #endif
    private var _isRunning = false

    init(ringBuffer: MumboLockFreePCMRingBuffer) {
        self.ringBuffer = ringBuffer
        sentinel = .allocate(capacity: 1)
        sentinel.initialize(to: 0.0)
        renderChannelPtrs = .allocate(capacity: ringBuffer.maxChannels)
        for ch in 0..<ringBuffer.maxChannels {
            renderChannelPtrs.advanced(by: ch).initialize(to: sentinel)
        }
    }

    deinit {
        stop()
        renderChannelPtrs.deinitialize(count: ringBuffer.maxChannels)
        renderChannelPtrs.deallocate()
        sentinel.deinitialize(count: 1)
        sentinel.deallocate()
    }

    var isRunning: Bool {
        controlLock.lock()
        defer { controlLock.unlock() }
        return _isRunning
    }

    func ensureStarted(sampleRateHz: Int, channels: Int, preferredOutputDeviceUID: String? = nil) {
        let clampedRate = max(8_000, sampleRateHz)
        let clampedChannels = max(1, min(ringBuffer.maxChannels, channels))
        let normalizedUID = preferredOutputDeviceUID.flatMap {
            MumboAudioDevice.isSystemDefaultSelection($0) ? nil : $0
        }

        controlLock.lock()
        defer { controlLock.unlock() }

        #if os(macOS)
        if _isRunning
            && configuredRate == clampedRate
            && configuredChannels == clampedChannels
            && configuredPreferredOutputUID == normalizedUID {
            return
        }
        let targetDeviceID = MumboSystemOutputRouter.queryEffectiveOutputDeviceID(
            preferredUID: normalizedUID
        ) ?? AudioDeviceID(kAudioObjectUnknown)
        ensureStartedLocked(
            clampedRate: clampedRate,
            clampedChannels: clampedChannels,
            normalizedUID: normalizedUID,
            targetDeviceID: targetDeviceID
        )
        #else
        if _isRunning && configuredRate == clampedRate && configuredChannels == clampedChannels {
            return
        }
        if !_isRunning && failedRate == clampedRate && failedChannels == clampedChannels {
            return
        }
        ensureStartedLocked(
            clampedRate: clampedRate,
            clampedChannels: clampedChannels,
            normalizedUID: normalizedUID
        )
        #endif
    }

    #if os(macOS)
    private func ensureStartedLocked(
        clampedRate: Int,
        clampedChannels: Int,
        normalizedUID: String?,
        targetDeviceID: AudioDeviceID
    ) {
        if _isRunning
            && configuredRate == clampedRate
            && configuredChannels == clampedChannels
            && configuredOutputDeviceID == targetDeviceID {
            configuredPreferredOutputUID = normalizedUID
            return
        }
        if !_isRunning
            && failedRate == clampedRate
            && failedChannels == clampedChannels
            && failedPreferredOutputUID == normalizedUID
            && failedOutputDeviceID == targetDeviceID {
            return
        }
        let drainForFormatChange = configuredRate != clampedRate || configuredChannels != clampedChannels
        stopLocked(drainRing: drainForFormatChange, clearFailure: true)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(clampedRate),
            channels: AVAudioChannelCount(clampedChannels),
            interleaved: false
        ) else {
            return
        }

        let newEngine = AVAudioEngine()
        if targetDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let outputUnit = newEngine.outputNode.audioUnit {
            _ = MumboSystemOutputRouter.applyOutputDevice(targetDeviceID, to: outputUnit)
        }

        let node = makeSourceNode(format: format)
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()

        var appliedCustomMap = false
        if targetDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let outputUnit = newEngine.outputNode.audioUnit {
            let outputInputChannels = Int(newEngine.outputNode.inputFormat(forBus: 0).channelCount)
            let effectiveInputChannels = outputInputChannels > 0 ? outputInputChannels : clampedChannels
            appliedCustomMap = MumboSystemOutputRouter.applyChannelMap(
                to: outputUnit,
                deviceID: targetDeviceID,
                inputChannelCount: effectiveInputChannels,
                resetIfNil: true
            )
        }

        do {
            try newEngine.start()
            engine = newEngine
            sourceNode = node
            configuredRate = clampedRate
            configuredChannels = clampedChannels
            failedRate = 0
            failedChannels = 0
            configuredPreferredOutputUID = normalizedUID
            configuredOutputDeviceID = targetDeviceID
            failedPreferredOutputUID = nil
            failedOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            hasAppliedCustomChannelMap = appliedCustomMap
            _isRunning = true
        } catch {
            // Headless environments or unavailable output routes fail open without crashing.
            // Record the failing format so the 100ms maintenance timer does not recreate engines endlessly.
            newEngine.stop()
            engine = nil
            sourceNode = nil
            configuredRate = 0
            configuredChannels = 0
            failedRate = clampedRate
            failedChannels = clampedChannels
            configuredPreferredOutputUID = nil
            configuredOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            failedPreferredOutputUID = normalizedUID
            failedOutputDeviceID = targetDeviceID
            hasAppliedCustomChannelMap = false
            _isRunning = false
        }
    }
    #else
    private func ensureStartedLocked(
        clampedRate: Int,
        clampedChannels: Int,
        normalizedUID: String?
    ) {
        _ = normalizedUID
        let drainForFormatChange = configuredRate != clampedRate || configuredChannels != clampedChannels
        stopLocked(drainRing: drainForFormatChange, clearFailure: true)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(clampedRate),
            channels: AVAudioChannelCount(clampedChannels),
            interleaved: false
        ) else {
            return
        }

        let newEngine = AVAudioEngine()
        let node = makeSourceNode(format: format)
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)

        do {
            try newEngine.start()
            engine = newEngine
            sourceNode = node
            configuredRate = clampedRate
            configuredChannels = clampedChannels
            failedRate = 0
            failedChannels = 0
            _isRunning = true
        } catch {
            newEngine.stop()
            engine = nil
            sourceNode = nil
            configuredRate = 0
            configuredChannels = 0
            failedRate = clampedRate
            failedChannels = clampedChannels
            _isRunning = false
        }
    }
    #endif

    private func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let capturedRing = ringBuffer
        let capturedPtrs = renderChannelPtrs
        let capturedSentinel = sentinel
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let totalFrames = Int(frameCount)
            let maxCh = min(abl.count, capturedRing.maxChannels)
            guard maxCh > 0, totalFrames > 0 else { return noErr }
            let minBytes = totalFrames * MemoryLayout<Float>.size
            for ch in 0..<maxCh {
                if let raw = abl[ch].mData, Int(abl[ch].mDataByteSize) >= minBytes {
                    capturedPtrs[ch] = raw.assumingMemoryBound(to: Float.self)
                } else {
                    capturedPtrs[ch] = capturedSentinel
                    return noErr
                }
            }
            capturedRing.readNonInterleaved(channels: capturedPtrs, channelCount: maxCh, frameCount: totalFrames)
            return noErr
        }
    }

    func refreshOutputRouting(preferredOutputDeviceUID: String?) {
        #if os(macOS)
        let normalizedUID = preferredOutputDeviceUID.flatMap {
            MumboAudioDevice.isSystemDefaultSelection($0) ? nil : $0
        }
        let targetDeviceID = MumboSystemOutputRouter.queryEffectiveOutputDeviceID(
            preferredUID: normalizedUID
        ) ?? AudioDeviceID(kAudioObjectUnknown)

        controlLock.lock()
        defer { controlLock.unlock() }
        guard _isRunning else { return }

        if configuredOutputDeviceID != targetDeviceID {
            ensureStartedLocked(
                clampedRate: configuredRate,
                clampedChannels: configuredChannels,
                normalizedUID: normalizedUID,
                targetDeviceID: targetDeviceID
            )
            return
        }

        configuredPreferredOutputUID = normalizedUID
        if targetDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let outputUnit = engine?.outputNode.audioUnit {
            let outputInputChannels = Int(engine?.outputNode.inputFormat(forBus: 0).channelCount ?? 0)
            let effectiveInputChannels = outputInputChannels > 0 ? outputInputChannels : max(1, configuredChannels)
            hasAppliedCustomChannelMap = MumboSystemOutputRouter.applyChannelMap(
                to: outputUnit,
                deviceID: targetDeviceID,
                inputChannelCount: effectiveInputChannels,
                resetIfNil: hasAppliedCustomChannelMap
            )
        }
        #endif
    }

    func stop() {
        controlLock.lock()
        defer { controlLock.unlock() }
        stopLocked(drainRing: true, clearFailure: true)
    }

    private func stopLocked(drainRing: Bool, clearFailure: Bool) {
        if let engine {
            engine.stop()
            if let sourceNode {
                engine.detach(sourceNode)
            }
        }
        engine = nil
        sourceNode = nil
        configuredRate = 0
        configuredChannels = 0
        #if os(macOS)
        configuredPreferredOutputUID = nil
        configuredOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
        hasAppliedCustomChannelMap = false
        #endif
        if clearFailure {
            failedRate = 0
            failedChannels = 0
            #if os(macOS)
            failedPreferredOutputUID = nil
            failedOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            #endif
        }
        _isRunning = false
        if drainRing {
            // Consumer-only drain preserves SPSC single-writer ownership even if capture is still in flight.
            ringBuffer.drain()
        }
    }
}

/// LiveKit `AudioCustomProcessingDelegate` wrapping a real-time safe `MumboAudioUnitDSPChain`
/// (plus optional dual Master Bus `M1` -> `M2`, lock-free pre-fader `input -> masterBus1/2`
/// sidechain ducking, and local `sidetone` `MON` monitor tap that never mutates uplink capture).
///
/// Audio callback invariants:
/// - Zero locks (`NSLock`, `os_unfair_lock`, etc.).
/// - Zero heap allocation or Swift array reallocation.
/// - Zero per-frame closure creation or string interpolation.
public final class LiveKitAudioRackProcessor: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
    private static let maxChannels = MumboAudioDSPHelpers.maxSupportedChannels

    public let trackKey: String
    public let chain: MumboAudioUnitDSPChain
    public let secondaryChain: MumboAudioUnitDSPChain?
    public let monitorTapChain: MumboAudioUnitDSPChain?
    public let monitorRingBuffer: MumboLockFreePCMRingBuffer?
    public let sidechainBus: MumboSidechainEnvelopeBus?
    public let primaryDucker: MumboSidechainDucker?
    public let secondaryDucker: MumboSidechainDucker?
    public let localLoopbackRingBuffer: MumboLockFreeMonitorRingBuffer?
    public let audioGate: MumboInStreamAudioGate?
    public let healthTracker: MumboAudioCallbackHealthTracker?
    public let inputChannelMapping: MumboAtomicInputChannelMapping?
    public let perRemoteDSPPool: MumboPerRemoteDSPTrackPool?
    public let voiceEnhancementSlot: MumboVoiceEnhancementSlot?
    public let farEndReferenceRingBuffer: MumboLockFreeMonitorRingBuffer?

    private let isInputTrack: Bool
    private let cachedName: String
    private let sentinelBuffer: UnsafeMutablePointer<Float>
    private let channelPointerStorage: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let monitorTapEnabledFlag: UnsafeMutablePointer<Int32>
    private let monitorTapGainBits: UnsafeMutablePointer<Int32>
    private let localLoopbackEnabledFlag: UnsafeMutablePointer<Int32>
    private let localLoopbackMutedFlag: UnsafeMutablePointer<Int32>
    private let localLoopbackGainBits: UnsafeMutablePointer<Int32>
    private let uplinkPausedFlag: UnsafeMutablePointer<Int32>
    private let sampleRateAtomic: UnsafeMutablePointer<Int32>
    private let channelCountAtomic: UnsafeMutablePointer<Int32>
    private let meterRMSBits: UnsafeMutablePointer<Int32>
    private let meterPeakBits: UnsafeMutablePointer<Int32>
    private let monitorRMSBits: UnsafeMutablePointer<Int32>
    private let monitorPeakBits: UnsafeMutablePointer<Int32>
    private let meterFrameCount: UnsafeMutablePointer<Int32>
    private let meterGateOpenFlag: UnsafeMutablePointer<Int32>
    private let meterHasProcessedFlag: UnsafeMutablePointer<Int32>

    public init(
        trackKey: String,
        chain: MumboAudioUnitDSPChain,
        secondaryChain: MumboAudioUnitDSPChain? = nil,
        monitorTapChain: MumboAudioUnitDSPChain? = nil,
        monitorRingBuffer: MumboLockFreePCMRingBuffer? = nil,
        sidechainBus: MumboSidechainEnvelopeBus? = nil,
        primaryDucker: MumboSidechainDucker? = nil,
        secondaryDucker: MumboSidechainDucker? = nil,
        localLoopbackRingBuffer: MumboLockFreeMonitorRingBuffer? = nil,
        audioGate: MumboInStreamAudioGate? = nil,
        healthTracker: MumboAudioCallbackHealthTracker? = nil,
        inputChannelMapping: MumboAtomicInputChannelMapping? = nil,
        perRemoteDSPPool: MumboPerRemoteDSPTrackPool? = nil,
        voiceEnhancementSlot: MumboVoiceEnhancementSlot? = nil,
        farEndReferenceRingBuffer: MumboLockFreeMonitorRingBuffer? = nil
    ) {
        self.trackKey = trackKey
        self.chain = chain
        self.secondaryChain = secondaryChain
        self.monitorTapChain = monitorTapChain
        self.monitorRingBuffer = monitorRingBuffer
        self.sidechainBus = sidechainBus
        self.primaryDucker = primaryDucker
        self.secondaryDucker = secondaryDucker
        self.localLoopbackRingBuffer = localLoopbackRingBuffer
        self.audioGate = audioGate
        self.healthTracker = healthTracker
        self.inputChannelMapping = inputChannelMapping
        self.perRemoteDSPPool = perRemoteDSPPool
        self.voiceEnhancementSlot = voiceEnhancementSlot
        self.farEndReferenceRingBuffer = farEndReferenceRingBuffer
        self.isInputTrack = (trackKey == MumboTrackKey.input.rawKey)
        self.cachedName = "mumbo_au_rack_\(trackKey)"

        // Allocate fixed pointer slots once; point to an owned sentinel buffer until first callback.
        sentinelBuffer = .allocate(capacity: 1)
        sentinelBuffer.initialize(to: 0)
        channelPointerStorage = .allocate(capacity: Self.maxChannels)
        for ch in 0..<Self.maxChannels {
            channelPointerStorage.advanced(by: ch).initialize(to: sentinelBuffer)
        }

        monitorTapEnabledFlag = .allocate(capacity: 1)
        monitorTapEnabledFlag.initialize(to: 0)
        monitorTapGainBits = .allocate(capacity: 1)
        monitorTapGainBits.initialize(to: Int32(bitPattern: Float(1.0).bitPattern))
        localLoopbackEnabledFlag = .allocate(capacity: 1)
        localLoopbackEnabledFlag.initialize(to: 0)
        localLoopbackMutedFlag = .allocate(capacity: 1)
        localLoopbackMutedFlag.initialize(to: 0)
        localLoopbackGainBits = .allocate(capacity: 1)
        localLoopbackGainBits.initialize(to: Int32(bitPattern: Float(MumboLoopbackDefaults.defaultGain).bitPattern))
        uplinkPausedFlag = .allocate(capacity: 1)
        uplinkPausedFlag.initialize(to: 0)
        sampleRateAtomic = .allocate(capacity: 1)
        sampleRateAtomic.initialize(to: 48_000)
        channelCountAtomic = .allocate(capacity: 1)
        channelCountAtomic.initialize(to: 1)
        meterRMSBits = .allocate(capacity: 1)
        meterRMSBits.initialize(to: 0)
        meterPeakBits = .allocate(capacity: 1)
        meterPeakBits.initialize(to: 0)
        monitorRMSBits = .allocate(capacity: 1)
        monitorRMSBits.initialize(to: 0)
        monitorPeakBits = .allocate(capacity: 1)
        monitorPeakBits.initialize(to: 0)
        meterFrameCount = .allocate(capacity: 1)
        meterFrameCount.initialize(to: 0)
        meterGateOpenFlag = .allocate(capacity: 1)
        meterGateOpenFlag.initialize(to: 0)
        meterHasProcessedFlag = .allocate(capacity: 1)
        meterHasProcessedFlag.initialize(to: 0)

        super.init()
    }

    deinit {
        channelPointerStorage.deinitialize(count: Self.maxChannels)
        channelPointerStorage.deallocate()
        sentinelBuffer.deinitialize(count: 1)
        sentinelBuffer.deallocate()
        monitorTapEnabledFlag.deinitialize(count: 1)
        monitorTapEnabledFlag.deallocate()
        monitorTapGainBits.deinitialize(count: 1)
        monitorTapGainBits.deallocate()
        localLoopbackEnabledFlag.deinitialize(count: 1)
        localLoopbackEnabledFlag.deallocate()
        localLoopbackMutedFlag.deinitialize(count: 1)
        localLoopbackMutedFlag.deallocate()
        localLoopbackGainBits.deinitialize(count: 1)
        localLoopbackGainBits.deallocate()
        uplinkPausedFlag.deinitialize(count: 1)
        uplinkPausedFlag.deallocate()
        sampleRateAtomic.deinitialize(count: 1)
        sampleRateAtomic.deallocate()
        channelCountAtomic.deinitialize(count: 1)
        channelCountAtomic.deallocate()
        meterRMSBits.deinitialize(count: 1)
        meterRMSBits.deallocate()
        meterPeakBits.deinitialize(count: 1)
        meterPeakBits.deallocate()
        monitorRMSBits.deinitialize(count: 1)
        monitorRMSBits.deallocate()
        monitorPeakBits.deinitialize(count: 1)
        monitorPeakBits.deallocate()
        meterFrameCount.deinitialize(count: 1)
        meterFrameCount.deallocate()
        meterGateOpenFlag.deinitialize(count: 1)
        meterGateOpenFlag.deallocate()
        meterHasProcessedFlag.deinitialize(count: 1)
        meterHasProcessedFlag.deallocate()
    }

    public var audioProcessingName: String {
        cachedName
    }

    public func configuredFormat() -> (sampleRateHz: Int, channels: Int) {
        (
            sampleRateHz: Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic))),
            channels: max(1, min(Self.maxChannels, Int(MumboLockFreeAtomics.loadInt32(channelCountAtomic))))
        )
    }

    /// Reads the latest real-time PCM level telemetry lock-free off the audio thread.
    public func meterSnapshot() -> MumboAudioLevelSnapshot {
        MumboAudioLevelSnapshot(
            rms: MumboLockFreeAtomics.loadFloat(meterRMSBits),
            peak: MumboLockFreeAtomics.loadFloat(meterPeakBits),
            frameCount: Int(MumboLockFreeAtomics.loadInt32(meterFrameCount)),
            sampleRateHz: Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic))),
            isGateOpen: MumboLockFreeAtomics.loadBool(meterGateOpenFlag),
            hasProcessedFrames: MumboLockFreeAtomics.loadBool(meterHasProcessedFlag)
        )
    }

    /// Reads the latest pre-mute local input monitor PCM level telemetry lock-free off the audio thread.
    /// Strictly for local UI metering; never transmitted over LiveKit or control plane.
    public func inputMonitorLevelSnapshot() -> MumboAudioLevelSnapshot {
        MumboAudioLevelSnapshot(
            rms: MumboLockFreeAtomics.loadFloat(monitorRMSBits),
            peak: MumboLockFreeAtomics.loadFloat(monitorPeakBits),
            frameCount: Int(MumboLockFreeAtomics.loadInt32(meterFrameCount)),
            sampleRateHz: Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic))),
            isGateOpen: MumboLockFreeAtomics.loadBool(meterGateOpenFlag),
            hasProcessedFrames: MumboLockFreeAtomics.loadBool(meterHasProcessedFlag)
        )
    }

    /// Clears cached meter values on teardown/disconnect so stale levels never bleed across sessions.
    public func resetMeter() {
        MumboLockFreeAtomics.storeFloat(0.0, to: meterRMSBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: meterPeakBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: monitorRMSBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: monitorPeakBits)
        MumboLockFreeAtomics.storeInt32(0, to: meterFrameCount)
        MumboLockFreeAtomics.storeBool(false, to: meterGateOpenFlag)
        MumboLockFreeAtomics.storeBool(false, to: meterHasProcessedFlag)
        if isInputTrack {
            sidechainBus?.publishPreFaderRMS(0.0, for: .input)
        } else {
            primaryDucker?.requestReset()
            secondaryDucker?.requestReset()
            sidechainBus?.publishDuckGain(1.0, for: .masterBus1)
            sidechainBus?.publishDuckGain(1.0, for: .masterBus2)
        }
    }

    public func setMonitorTap(enabled: Bool, gain: Float) {
        MumboLockFreeAtomics.storeBool(enabled, to: monitorTapEnabledFlag)
        MumboLockFreeAtomics.storeFloat(MumboAudioRackConfig.sanitizeSendGain(gain), to: monitorTapGainBits)
    }

    /// Configures lock-free post-DSP / post-VAD-gate local loopback tapping off the audio thread.
    /// Note: does NOT call `localLoopbackRingBuffer.reset()` here because an active consumer
    /// render thread may still be reading; callers must stop the consumer engine before resetting.
    public func setLocalLoopback(enabled: Bool, gain: Float, muted: Bool) {
        MumboLockFreeAtomics.storeFloat(Float(MumboLoopbackDefaults.clampGain(Double(gain))), to: localLoopbackGainBits)
        MumboLockFreeAtomics.storeBool(muted, to: localLoopbackMutedFlag)
        MumboLockFreeAtomics.storeBool(enabled, to: localLoopbackEnabledFlag)
    }

    public func setLocalLoopbackGain(_ gain: Float) {
        MumboLockFreeAtomics.storeFloat(Float(MumboLoopbackDefaults.clampGain(Double(gain))), to: localLoopbackGainBits)
    }

    public func setLocalLoopbackMuted(_ muted: Bool) {
        MumboLockFreeAtomics.storeBool(muted, to: localLoopbackMutedFlag)
    }

    /// Pauses or resumes normal channel uplink in place (zeroes capture buffer AFTER monitor tap).
    public func setUplinkPaused(_ paused: Bool) {
        MumboLockFreeAtomics.storeBool(paused, to: uplinkPausedFlag)
    }

    public func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        let clamped = max(1, min(Self.maxChannels, channels))
        let clampedRate = max(8_000, sampleRateHz)
        let maxFrames = max(1_024, clampedRate / 25)
        MumboLockFreeAtomics.storeInt32(Int32(clamping: clampedRate), to: sampleRateAtomic)
        MumboLockFreeAtomics.storeInt32(Int32(clamping: clamped), to: channelCountAtomic)
        chain.configure(sampleRate: clampedRate, channels: clamped, maxFrames: maxFrames)
        secondaryChain?.configure(sampleRate: clampedRate, channels: clamped, maxFrames: maxFrames)
        monitorTapChain?.configure(sampleRate: clampedRate, channels: clamped, maxFrames: maxFrames)
    }

    public func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        // Lock-free, zero-allocation, zero-ObjC 1/8 callback latency sampling.
        let sampleStartNs: UInt64
        if let healthTracker {
            let shouldSample = isInputTrack
                ? healthTracker.shouldSampleInputLatency()
                : healthTracker.shouldSampleOutputLatency()
            sampleStartNs = shouldSample ? mumboMonotonicNowNs() : 0
        } else {
            sampleStartNs = 0
        }
        defer {
            // Silent frames also update health timestamps so silence is never mistaken for a stall.
            if let healthTracker {
                let endNs = mumboMonotonicNowNs()
                if isInputTrack {
                    healthTracker.recordInputCallback(uptimeNs: endNs)
                    if sampleStartNs != 0 {
                        healthTracker.recordInputCallbackDuration(endNs >= sampleStartNs ? endNs - sampleStartNs : 0)
                    }
                } else {
                    healthTracker.recordOutputCallback(uptimeNs: endNs)
                    if sampleStartNs != 0 {
                        healthTracker.recordOutputCallbackDuration(endNs >= sampleStartNs ? endNs - sampleStartNs : 0)
                    }
                }
            }
        }

        let channels = audioBuffer.channels
        let frames = audioBuffer.frames
        guard channels > 0, frames > 0 else { return }

        let safeChannels = min(channels, Self.maxChannels)
        for ch in 0..<safeChannels {
            channelPointerStorage[ch] = audioBuffer.rawBuffer(forChannel: ch)
        }

        // Apply lock-free multichannel input mapping (Mono 1..N / Stereo Pair L,R) before
        // pre-fader RMS publish, insert chain, and gate. Fast-path no-op in `.stereoMix`.
        if isInputTrack, let mapping = inputChannelMapping?.load(), mapping.mode != .stereoMix {
            switch mapping.mode {
            case .stereoMix:
                break
            case .mono:
                let idx = MumboInputChannelMapping.clampIndex(mapping.monoChannel, deviceChannelCount: channels) - 1
                let src = audioBuffer.rawBuffer(forChannel: idx)
                for i in 0..<frames {
                    let s = src[i].isFinite ? src[i] : 0.0
                    for ch in 0..<safeChannels {
                        channelPointerStorage[ch][i] = s
                    }
                }
            case .stereoPair:
                let leftIdx = MumboInputChannelMapping.clampIndex(mapping.stereoLeftChannel, deviceChannelCount: channels) - 1
                let rightIdx = MumboInputChannelMapping.clampIndex(mapping.stereoRightChannel, deviceChannelCount: channels) - 1
                let srcL = audioBuffer.rawBuffer(forChannel: leftIdx)
                let srcR = audioBuffer.rawBuffer(forChannel: rightIdx)
                if safeChannels == 1 {
                    let dst = channelPointerStorage[0]
                    for i in 0..<frames {
                        let l = srcL[i].isFinite ? srcL[i] : 0.0
                        let r = srcR[i].isFinite ? srcR[i] : 0.0
                        dst[i] = 0.5 * (l + r)
                    }
                } else {
                    let dstL = channelPointerStorage[0]
                    let dstR = channelPointerStorage[1]
                    for i in 0..<frames {
                        let l = srcL[i].isFinite ? srcL[i] : 0.0
                        let r = srcR[i].isFinite ? srcR[i] : 0.0
                        dstL[i] = l
                        dstR[i] = r
                    }
                }
            }
        }

        // Publish pre-fader `input` RMS BEFORE insert chain or gate processing so sidechain
        // ducking responds to raw mic speech with zero extra latency (Option B / ADR 0005).
        if isInputTrack, let sidechainBus {
            if audioGate?.isSidechainKeySuppressed == true {
                sidechainBus.publishPreFaderRMS(0.0, for: .input)
                perRemoteDSPPool?.setLocalInputPreFaderRMS(0.0)
            } else {
                let preLevels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                    from: channelPointerStorage,
                    channelCount: safeChannels,
                    frameOffset: 0,
                    frameCount: frames,
                    scale: MumboAudioDSPHelpers.int16ToUnit
                )
                sidechainBus.publishPreFaderRMS(preLevels.rms, for: .input)
                perRemoteDSPPool?.setLocalInputPreFaderRMS(preLevels.rms)
            }
        }

        chain.processInPlace(channels: channelPointerStorage, channelCount: safeChannels, frameCount: frames)

        let clampedFrames = Int32(max(0, min(Int(Int32.max), frames)))
        let currentRate = Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic)))
        if isInputTrack, let audioGate {
            audioGate.processInPlace(
                channels: channelPointerStorage,
                channelCount: safeChannels,
                frameCount: frames,
                sampleRateHz: currentRate,
                sampleScale: MumboAudioDSPHelpers.int16ToUnit
            )
            // Reuse the gate's single-pass atomic RMS/peak computation (zero double-scan, zero lock/alloc/ObjC).
            let gateSnap = audioGate.meterSnapshot()
            if let voiceEnhancementSlot {
                voiceEnhancementSlot.processInPlace(
                    channels: channelPointerStorage,
                    channelCount: safeChannels,
                    frameCount: frames,
                    sampleRateHz: currentRate,
                    targetSpeechProbability: gateSnap.isGateOpen ? 1.0 : 0.0,
                    sampleScale: MumboAudioDSPHelpers.int16ToUnit
                )
            }
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.rawInputRMS)), to: meterRMSBits)
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.rawInputPeak)), to: meterPeakBits)
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.preMuteInputRMS)), to: monitorRMSBits)
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.preMuteInputPeak)), to: monitorPeakBits)
            MumboLockFreeAtomics.storeInt32(clampedFrames, to: meterFrameCount)
            MumboLockFreeAtomics.storeBool(gateSnap.isGateOpen, to: meterGateOpenFlag)
            if !MumboLockFreeAtomics.loadBool(meterHasProcessedFlag) {
                MumboLockFreeAtomics.storeBool(true, to: meterHasProcessedFlag)
            }
        } else {
            if let primaryDucker, let sidechainBus {
                let keyRMS = sidechainBus.loadPreFaderRMS(for: .input)
                let gain1 = primaryDucker.processNonInterleavedInPlace(
                    channels: channelPointerStorage,
                    channelCount: safeChannels,
                    frameCount: frames,
                    sampleRateHz: currentRate,
                    keyRMS: keyRMS
                )
                sidechainBus.publishDuckGain(gain1, for: .masterBus1)
            }
            if let secondaryChain {
                secondaryChain.processInPlace(channels: channelPointerStorage, channelCount: safeChannels, frameCount: frames)
            }
            if let secondaryDucker, let sidechainBus {
                let keyRMS = sidechainBus.loadPreFaderRMS(for: .input)
                let gain2 = secondaryDucker.processNonInterleavedInPlace(
                    channels: channelPointerStorage,
                    channelCount: safeChannels,
                    frameCount: frames,
                    sampleRateHz: currentRate,
                    keyRMS: keyRMS
                )
                sidechainBus.publishDuckGain(gain2, for: .masterBus2)
            }
            // Lock-free far-end reference tap for non-ducking software-AEC residual fallback & ERLE telemetry.
            // Read-only copy: render PCM is never mutated, and skipped completely in Hi-Res / .off bypass.
            if let farEndRing = farEndReferenceRingBuffer,
               voiceEnhancementSlot?.isFarEndReferenceTapEnabled == true {
                farEndRing.write(
                    channels: channelPointerStorage,
                    channelCount: safeChannels,
                    frameCount: frames,
                    sampleScale: MumboAudioDSPHelpers.int16ToUnit
                )
            }
            let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                from: channelPointerStorage,
                channelCount: safeChannels,
                frameOffset: 0,
                frameCount: frames,
                scale: MumboAudioDSPHelpers.int16ToUnit
            )
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, levels.rms)), to: meterRMSBits)
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, levels.peak)), to: meterPeakBits)
            MumboLockFreeAtomics.storeInt32(clampedFrames, to: meterFrameCount)
            MumboLockFreeAtomics.storeBool(false, to: meterGateOpenFlag)
            if !MumboLockFreeAtomics.loadBool(meterHasProcessedFlag) {
                MumboLockFreeAtomics.storeBool(true, to: meterHasProcessedFlag)
            }
        }

        // Lock-free post-DSP / post-VAD-gate tap into local loopback ring buffer.
        // Zero locks, zero allocations, zero Objective-C message sends.
        if isInputTrack,
           let ringBuffer = localLoopbackRingBuffer,
           MumboLockFreeAtomics.loadBool(localLoopbackEnabledFlag),
           !MumboLockFreeAtomics.loadBool(localLoopbackMutedFlag) {
            ringBuffer.write(
                channels: channelPointerStorage,
                channelCount: safeChannels,
                frameCount: frames,
                sampleScale: MumboAudioDSPHelpers.int16ToUnit
            )
        }

        if let monitorTapChain, MumboLockFreeAtomics.loadBool(monitorTapEnabledFlag) {
            let gain = MumboLockFreeAtomics.loadFloat(monitorTapGainBits)
            monitorTapChain.processToMonitorScratch(
                channels: channelPointerStorage,
                channelCount: safeChannels,
                frameCount: frames,
                sendGain: gain,
                monitorRingBuffer: monitorRingBuffer
            )
        }

        // Normal channel uplink safety guardrail: when local/server loopback is active,
        // zero the capture buffer AFTER tapping so zero audio leaks to the public channel.
        if isInputTrack, MumboLockFreeAtomics.loadBool(uplinkPausedFlag) {
            for ch in 0..<safeChannels {
                let buf = channelPointerStorage[ch]
                for i in 0..<frames {
                    buf[i] = 0.0
                }
            }
        }
    }

    public func audioProcessingRelease() {
        // Intentionally zero-allocation: do not mutate arrays or tear down lock-free state here.
    }
}

/// Decouples `MumboUI/AudioPluginRackManager` from `LiveKit` imports while pushing active
/// `[AVAudioUnit]` chains, dry/wet mix values, stage gains, sidechain ducking configs,
/// and validated `TrackSendRoute`s into LiveKit's 4 fixed rack tracks (`input`, `sidetone`,
/// `masterBus1`, `masterBus2`).
public final class LiveKitAudioRackBridge: @unchecked Sendable {
    public static let shared = LiveKitAudioRackBridge()

    public let inputChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.input.rawKey)
    public let sidetoneChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.sidetone.rawKey)
    public let masterBus1Chain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.masterBus1.rawKey)
    public let masterBus2Chain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.masterBus2.rawKey)
    public let sidechainBus = MumboSidechainEnvelopeBus()
    public let masterBus1Ducker = MumboSidechainDucker(config: .disabled)
    public let masterBus2Ducker = MumboSidechainDucker(config: .disabled)
    public let sidetoneRingBuffer = MumboLockFreePCMRingBuffer(maxChannels: 2, capacityFrames: 16_384)
    public let inputGate = MumboInStreamAudioGate(mode: .vad, postVADAGCEnabled: true)
    public let localLoopbackRingBuffer = MumboLockFreeMonitorRingBuffer(capacityFrames: 16_384, maxChannels: 2)
    /// Pre-allocated lock-free SPSC far-end reference buffer fed by `masterBusProcessor`
    /// (`renderPreProcessingDelegate`) and drained by `voiceEnhancementSlot` on capture.
    public let farEndReferenceRingBuffer = MumboLockFreeMonitorRingBuffer(capacityFrames: 16_384, maxChannels: 2)
    public let healthTracker = MumboAudioCallbackHealthTracker()
    public let inputChannelMapping = MumboAtomicInputChannelMapping()
    /// Fixed-capacity (`<= 8` tracks) built-in per-remote pre-mix DSP pool (macOS desktop only,
    /// gated off by default until physical loudspeaker AEC/ERLE gate passes per ADR 0005).
    public let perRemoteDSPPool = MumboPerRemoteDSPTrackPool(maxTracks: MumboPerRemoteDSPTrackPool.defaultMaxTracks)
    /// Optional lock-free neural 3A / BVC capture extension slot (zero-overhead pass-through when unconfigured).
    public lazy var voiceEnhancementSlot = MumboVoiceEnhancementSlot(
        farEndReferenceRingBuffer: farEndReferenceRingBuffer
    )

    /// Backwards-compatible alias for the primary master bus (`masterBus1`).
    public var masterBusChain: MumboAudioUnitDSPChain { masterBus1Chain }

    private lazy var sidetonePlayer = MumboLocalSidetonePlayer(ringBuffer: sidetoneRingBuffer)
    private lazy var inputProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.input.rawKey,
        chain: inputChain,
        monitorTapChain: sidetoneChain,
        monitorRingBuffer: sidetoneRingBuffer,
        sidechainBus: sidechainBus,
        localLoopbackRingBuffer: localLoopbackRingBuffer,
        audioGate: inputGate,
        healthTracker: healthTracker,
        inputChannelMapping: inputChannelMapping,
        perRemoteDSPPool: perRemoteDSPPool,
        voiceEnhancementSlot: voiceEnhancementSlot,
        farEndReferenceRingBuffer: farEndReferenceRingBuffer
    )
    private lazy var masterBusProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.masterBus1.rawKey,
        chain: masterBus1Chain,
        secondaryChain: masterBus2Chain,
        sidechainBus: sidechainBus,
        primaryDucker: masterBus1Ducker,
        secondaryDucker: masterBus2Ducker,
        audioGate: nil,
        healthTracker: healthTracker,
        voiceEnhancementSlot: voiceEnhancementSlot,
        farEndReferenceRingBuffer: farEndReferenceRingBuffer
    )

    // Control-thread synchronization only (never acquired on audio callback threads).
    private let lock = NSLock()
    private let controlQueue = DispatchQueue(label: "com.mumbo.audioRack.control", qos: .utility)
    private var maintenanceTimer: DispatchSourceTimer?
    private var _isAttached = false
    private var _isSafeModeEnabled = false
    private var _isCustomRendererEnabled = MumboCustomAudioIOGate.defaultCustomRendererEnabled
    private var _onAutoBypassed: (@Sendable (String, String) -> Void)?
    private var _activeRoutes: [TrackSendRoute] = []
    private var _sidetoneEnabled = false
    private var _preferredOutputDeviceUID: String?
    private var _duckingConfig: MumboSidechainDuckingConfig = .default
    private var _master1SidechainGain: Float?
    private var _master2SidechainGain: Float?

    private init() {
        let forwardBypass: @Sendable (String, String) -> Void = { [weak self] trackKey, pluginID in
            guard let self else { return }
            self.lock.lock()
            let handler = self._onAutoBypassed
            self.lock.unlock()
            handler?(trackKey, pluginID)
        }
        inputChain.setAutoBypassHandler(forwardBypass)
        sidetoneChain.setAutoBypassHandler(forwardBypass)
        masterBus1Chain.setAutoBypassHandler(forwardBypass)
        masterBus2Chain.setAutoBypassHandler(forwardBypass)
    }

    public var isSafeModeEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isSafeModeEnabled
        }
        set {
            lock.lock()
            _isSafeModeEnabled = newValue
            if newValue {
                _isCustomRendererEnabled = false
            }
            lock.unlock()
            perRemoteDSPPool.setSafeMode(newValue)
            if newValue {
                perRemoteDSPPool.clearAll()
                clearAllChains()
                detachProcessors()
            }
        }
    }

    /// Whether the experimental per-remote custom renderer (Option A) is active.
    /// Defaults strictly to `false` until a physical-device AEC/ERLE gate report passes.
    public var isCustomRendererEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCustomRendererEnabled
    }

    /// Enables or disables the gated macOS desktop per-remote custom renderer.
    /// Always refuses to enable unless Safe Mode is off, platform is macOS, and a passing
    /// `MumboCustomAudioIOGateVerdict` is provided.
    @discardableResult
    public func setCustomRendererEnabled(
        _ enabled: Bool,
        gateVerdict: MumboCustomAudioIOGateVerdict? = nil
    ) -> Bool {
        if !enabled {
            lock.lock()
            _isCustomRendererEnabled = false
            lock.unlock()
            perRemoteDSPPool.clearAll()
            return false
        }
        #if os(macOS)
        guard let gateVerdict, gateVerdict.allowDefaultCustomRenderer else {
            return false
        }
        lock.lock()
        guard !_isSafeModeEnabled else {
            lock.unlock()
            return false
        }
        _isCustomRendererEnabled = true
        lock.unlock()
        return true
        #else
        return false
        #endif
    }

    /// Updates lock-free multichannel input mapping clamped to the active input device channel count.
    public func syncInputChannelMapping(_ mapping: MumboInputChannelMapping, deviceChannelCount: Int) {
        inputChannelMapping.update(mapping, deviceChannelCount: deviceChannelCount)
    }

    /// Updates the preferred output device UID for local `MON` sidetone playback without
    /// instantiating or starting an audio engine while idle.
    public func setPreferredOutputDeviceUID(_ uid: String?) {
        let normalized = uid.flatMap { MumboAudioDevice.isSystemDefaultSelection($0) ? nil : $0 }
        lock.lock()
        _preferredOutputDeviceUID = normalized
        let shouldRefresh = _isAttached && !_isSafeModeEnabled && _sidetoneEnabled
        lock.unlock()

        if shouldRefresh {
            sidetonePlayer.refreshOutputRouting(preferredOutputDeviceUID: normalized)
        }
    }

    /// Re-evaluates the local `MON` sidetone output device and speaker channel map off the audio thread.
    public func refreshSidetoneOutputRoute() {
        lock.lock()
        let shouldRefresh = _isAttached && !_isSafeModeEnabled && _sidetoneEnabled
        let preferredUID = _preferredOutputDeviceUID
        lock.unlock()

        if shouldRefresh {
            sidetonePlayer.refreshOutputRouting(preferredOutputDeviceUID: preferredUID)
        }
    }

    public func setAutoBypassHandler(_ handler: (@Sendable (String, String) -> Void)?) {
        lock.lock()
        _onAutoBypassed = handler
        lock.unlock()
    }

    /// Updates the AU chain for any of the 4 fixed tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`).
    /// Legacy `"masterBus"` is migrated automatically to `"masterBus1"`.
    public func syncTrack(
        trackKey: String,
        audioUnits: [AVAudioUnit],
        stageGains: [Float],
        pluginIDs: [String] = [],
        mixes: [Float] = []
    ) {
        let canonical = MumboTrackKey.migrateRawKey(trackKey)
        if canonical == MumboTrackKey.input.rawKey {
            inputChain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs, mixes: mixes)
        } else if canonical == MumboTrackKey.sidetone.rawKey {
            sidetoneChain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs, mixes: mixes)
        } else if canonical == MumboTrackKey.masterBus1.rawKey {
            masterBus1Chain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs, mixes: mixes)
        } else if canonical == MumboTrackKey.masterBus2.rawKey {
            masterBus2Chain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs, mixes: mixes)
        }
    }

    /// Updates built-in sidechain ducking parameters for `masterBus1` / `masterBus2` lock-free.
    public func syncDuckingConfig(_ config: MumboSidechainDuckingConfig) {
        let sanitized = config.sanitized
        lock.lock()
        _duckingConfig = sanitized
        let safeMode = _isSafeModeEnabled
        let m1Gain = _master1SidechainGain
        let m2Gain = _master2SidechainGain
        lock.unlock()

        applyDuckingConfigs(base: sanitized, safeMode: safeMode, m1RouteGain: m1Gain, m2RouteGain: m2Gain)
    }

    /// Synchronizes validated send routes.
    ///
    /// Enforces both structural invariants:
    /// - `sidetone` only taps `input` `.audio` sends and plays locally without mutating uplink capture.
    /// - Master Buses (`masterBus1`, `masterBus2`) never re-mix upstream `.audio` sends (prevents comb filtering),
    ///   while `.sidechain` sends from `input` drive the lock-free pre-fader ducking envelope.
    public func syncRoutes(_ routes: [TrackSendRoute]) {
        let sanitized = MumboTrackSendRouter.sanitizedRoutes(routes)
        let sidetoneSends = MumboTrackSendRouter.effectiveMixableAudioSends(
            for: MumboTrackKey.sidetone.rawKey,
            routes: sanitized
        )
        let activeSidetone = sidetoneSends.first
        inputProcessor.setMonitorTap(enabled: activeSidetone != nil, gain: activeSidetone?.gain ?? 1.0)

        // Intentionally ignore mixable audio sends targeting Master Bus (anti-comb-filter invariant).
        _ = MumboTrackSendRouter.effectiveMixableAudioSends(for: MumboTrackKey.masterBus1.rawKey, routes: sanitized)
        _ = MumboTrackSendRouter.effectiveMixableAudioSends(for: MumboTrackKey.masterBus2.rawKey, routes: sanitized)

        let m1InputSidechain = MumboTrackSendRouter.effectiveSidechainSends(
            for: MumboTrackKey.masterBus1.rawKey,
            routes: sanitized
        ).first { $0.sourceKey == MumboTrackKey.input.rawKey }
        let m2InputSidechain = MumboTrackSendRouter.effectiveSidechainSends(
            for: MumboTrackKey.masterBus2.rawKey,
            routes: sanitized
        ).first { $0.sourceKey == MumboTrackKey.input.rawKey }

        lock.lock()
        _activeRoutes = sanitized
        _sidetoneEnabled = activeSidetone != nil
        _master1SidechainGain = m1InputSidechain?.gain
        _master2SidechainGain = m2InputSidechain?.gain
        let baseConfig = _duckingConfig
        let safeMode = _isSafeModeEnabled
        let shouldPlaySidetone = _isAttached && !_isSafeModeEnabled && activeSidetone != nil
        lock.unlock()

        applyDuckingConfigs(
            base: baseConfig,
            safeMode: safeMode,
            m1RouteGain: m1InputSidechain?.gain,
            m2RouteGain: m2InputSidechain?.gain
        )
        reconcileSidetonePlayback(shouldRun: shouldPlaySidetone)
    }

    /// Whether LiveKit audio processing delegates are currently attached.
    public var isAttached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isAttached
    }

    /// Attaches LiveKit audio processing delegates only when joining a voice room (and Safe Mode is off).
    public func attachProcessors() {
        lock.lock()
        guard !_isSafeModeEnabled, !_isAttached else {
            lock.unlock()
            return
        }
        _isAttached = true
        let shouldPlaySidetone = _sidetoneEnabled
        lock.unlock()

        AudioManager.shared.capturePostProcessingDelegate = inputProcessor
        AudioManager.shared.renderPreProcessingDelegate = masterBusProcessor
        startMaintenanceTimer()
        reconcileSidetonePlayback(shouldRun: shouldPlaySidetone)
    }

    /// Resets transient per-room meters and sidechain bus values during a warm same-server
    /// channel switch without detaching `AudioManager` processing delegates or stopping sidetone.
    public func resetTransientMeters() {
        inputProcessor.resetMeter()
        masterBusProcessor.resetMeter()
        sidechainBus.reset()
        voiceEnhancementSlot.requestEchoSuppressorReset()
        drainAutoBypassEvents()
        reclaimRetiredSnapshots()
    }

    /// Cleanly detaches LiveKit audio processing delegates on disconnect / room teardown.
    public func detachProcessors() {
        lock.lock()
        guard _isAttached else {
            lock.unlock()
            return
        }
        _isAttached = false
        lock.unlock()

        stopMaintenanceTimer()
        AudioManager.shared.capturePostProcessingDelegate = nil
        AudioManager.shared.renderPreProcessingDelegate = nil
        sidetonePlayer.stop()
        farEndReferenceRingBuffer.reset()
        voiceEnhancementSlot.requestEchoSuppressorReset()
        inputProcessor.resetMeter()
        masterBusProcessor.resetMeter()
        sidechainBus.reset()
        drainAutoBypassEvents()
        reclaimRetiredSnapshots()
    }

    public func setLocalLoopback(enabled: Bool, gain: Float, muted: Bool) {
        inputProcessor.setLocalLoopback(enabled: enabled, gain: gain, muted: muted)
    }

    public func setLocalLoopbackGain(_ gain: Float) {
        inputProcessor.setLocalLoopbackGain(gain)
    }

    public func setLocalLoopbackMuted(_ muted: Bool) {
        inputProcessor.setLocalLoopbackMuted(muted)
    }

    public func setUplinkPaused(_ paused: Bool) {
        inputProcessor.setUplinkPaused(paused)
    }

    /// Resets the shared local loopback ring buffer. Call ONLY after both producer tap
    /// and consumer `AVAudioEngine` render node are stopped to preserve strict SPSC safety.
    public func resetLocalLoopbackRingBufferWhenIdle() {
        localLoopbackRingBuffer.reset()
    }

    public func clearAllChains() {
        inputChain.clear()
        sidetoneChain.clear()
        masterBus1Chain.clear()
        masterBus2Chain.clear()
        inputProcessor.setMonitorTap(enabled: false, gain: 0.0)
        masterBus1Ducker.setEnabled(false, sendGain: 0.0)
        masterBus2Ducker.setEnabled(false, sendGain: 0.0)
        sidechainBus.reset()
        sidetonePlayer.stop()
        inputProcessor.setLocalLoopback(enabled: false, gain: 0.0, muted: true)
        inputProcessor.setUplinkPaused(false)
        perRemoteDSPPool.clearAll()
        perRemoteDSPPool.setLocalInputPreFaderRMS(0.0)
    }

    /// Drains atomic auto-bypass notifications across all 4 chains off the audio thread.
    public func drainAutoBypassEvents() {
        inputChain.drainAutoBypassEvents()
        sidetoneChain.drainAutoBypassEvents()
        masterBus1Chain.drainAutoBypassEvents()
        masterBus2Chain.drainAutoBypassEvents()
    }

    public func reclaimRetiredSnapshots() {
        inputChain.reclaimRetiredSnapshots()
        sidetoneChain.reclaimRetiredSnapshots()
        masterBus1Chain.reclaimRetiredSnapshots()
        masterBus2Chain.reclaimRetiredSnapshots()
        perRemoteDSPPool.reclaimRetired()
    }

    /// Real-time lock-free input PCM telemetry from the capture post-processing delegate.
    public func inputLevelSnapshot() -> MumboAudioLevelSnapshot {
        inputProcessor.meterSnapshot()
    }

    /// Real-time lock-free pre-mute local input monitor PCM telemetry (strictly local UI metering).
    public func inputMonitorLevelSnapshot() -> MumboAudioLevelSnapshot {
        inputProcessor.inputMonitorLevelSnapshot()
    }

    /// Real-time lock-free output PCM telemetry from the render pre-processing delegate.
    public func outputLevelSnapshot() -> MumboAudioLevelSnapshot {
        masterBusProcessor.meterSnapshot()
    }

    /// Control-thread lock-free AEC / residual-echo telemetry snapshot (always unverified unless physical rig passes).
    public func aecTelemetrySnapshot() -> VoiceEnhancementAECTelemetry {
        voiceEnhancementSlot.aecTelemetrySnapshot()
    }

    public func meterSnapshot() -> MumboAudioRackMeterSnapshot {
        drainAutoBypassEvents()
        let inputMeter = inputChain.meterReading()
        let sidetoneMeter = sidetoneChain.meterReading()
        let master1Meter = masterBus1Chain.meterReading()
        let master2Meter = masterBus2Chain.meterReading()
        let procInput = inputProcessor.meterSnapshot()
        let procOutput = masterBusProcessor.meterSnapshot()

        let resolvedInputRMS = procInput.hasProcessedFrames ? procInput.rms : inputMeter.rms
        let resolvedInputPeak = procInput.hasProcessedFrames ? procInput.peak : inputMeter.peak
        let useProcOutput = procOutput.hasProcessedFrames && master2Meter.activePluginCount == 0
        let resolvedOutputRMS = useProcOutput ? procOutput.rms : master1Meter.rms
        let resolvedOutputPeak = useProcOutput ? procOutput.peak : master1Meter.peak

        lock.lock()
        let sidetoneOn = _sidetoneEnabled
        let m1SCActive = _master1SidechainGain != nil && _duckingConfig.enabled && !_isSafeModeEnabled
        let m2SCActive = _master2SidechainGain != nil && _duckingConfig.enabled && !_isSafeModeEnabled
        lock.unlock()

        return MumboAudioRackMeterSnapshot(
            inputRMS: resolvedInputRMS,
            inputPeak: resolvedInputPeak,
            outputRMS: resolvedOutputRMS,
            outputPeak: resolvedOutputPeak,
            activeInputPlugins: inputMeter.activePluginCount,
            activeMasterPlugins: master1Meter.activePluginCount,
            sampleRateHz: procInput.hasProcessedFrames ? procInput.sampleRateHz : inputMeter.sampleRateHz,
            bufferFrames: procInput.hasProcessedFrames ? procInput.frameCount : inputMeter.bufferFrames,
            sidetoneRMS: sidetoneMeter.rms,
            sidetonePeak: sidetoneMeter.peak,
            activeSidetonePlugins: sidetoneMeter.activePluginCount,
            masterBus2RMS: master2Meter.rms,
            masterBus2Peak: master2Meter.peak,
            activeMasterBus2Plugins: master2Meter.activePluginCount,
            sidetoneEnabled: sidetoneOn,
            masterBus1Enabled: true,
            masterBus2Enabled: master2Meter.activePluginCount > 0,
            inputPreFaderRMS: sidechainBus.loadPreFaderRMS(for: .input),
            masterBus1DuckGain: sidechainBus.loadDuckGain(for: .masterBus1),
            masterBus2DuckGain: sidechainBus.loadDuckGain(for: .masterBus2),
            masterBus1SidechainActive: m1SCActive,
            masterBus2SidechainActive: m2SCActive
        )
    }

    private func applyDuckingConfigs(
        base: MumboSidechainDuckingConfig,
        safeMode: Bool,
        m1RouteGain: Float?,
        m2RouteGain: Float?
    ) {
        var m1 = base
        if !safeMode, base.enabled, let routeGain = m1RouteGain {
            m1.enabled = true
            m1.sendGain = MumboAudioRackConfig.sanitizeSendGain(base.sendGain * routeGain)
        } else {
            m1.enabled = false
            sidechainBus.publishDuckGain(1.0, for: .masterBus1)
        }
        masterBus1Ducker.updateConfig(m1)

        var m2 = base
        if !safeMode, base.enabled, let routeGain = m2RouteGain {
            m2.enabled = true
            m2.sendGain = MumboAudioRackConfig.sanitizeSendGain(base.sendGain * routeGain)
        } else {
            m2.enabled = false
            sidechainBus.publishDuckGain(1.0, for: .masterBus2)
        }
        masterBus2Ducker.updateConfig(m2)
    }

    private func reconcileSidetonePlayback(shouldRun: Bool) {
        if shouldRun {
            lock.lock()
            let preferredUID = _preferredOutputDeviceUID
            lock.unlock()
            let fmt = inputProcessor.configuredFormat()
            sidetonePlayer.ensureStarted(
                sampleRateHz: fmt.sampleRateHz,
                channels: fmt.channels,
                preferredOutputDeviceUID: preferredUID
            )
        } else {
            sidetonePlayer.stop()
        }
    }

    private func startMaintenanceTimer() {
        lock.lock()
        maintenanceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.drainAutoBypassEvents()
            self.reclaimRetiredSnapshots()
            self.lock.lock()
            let shouldPlay = self._isAttached && !self._isSafeModeEnabled && self._sidetoneEnabled
            self.lock.unlock()
            self.reconcileSidetonePlayback(shouldRun: shouldPlay)
        }
        maintenanceTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func stopMaintenanceTimer() {
        lock.lock()
        let timer = maintenanceTimer
        maintenanceTimer = nil
        lock.unlock()
        timer?.cancel()
    }
}
