import AVFoundation
import Foundation
import LiveKit
import MumboCore

/// LiveKit `AudioCustomProcessingDelegate` wrapping a real-time safe `MumboAudioUnitDSPChain`
/// (plus an optional secondary post-mix chain for dual Master Bus `M1` -> `M2`, or a local
/// monitor tap for `sidetone` `MON` that never mutates the uplink capture buffer).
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
    public let localLoopbackRingBuffer: MumboLockFreeMonitorRingBuffer?
    public let audioGate: MumboInStreamAudioGate?
    public let healthTracker: MumboAudioCallbackHealthTracker?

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
    private let meterRMSBits: UnsafeMutablePointer<Int32>
    private let meterPeakBits: UnsafeMutablePointer<Int32>
    private let meterFrameCount: UnsafeMutablePointer<Int32>
    private let meterGateOpenFlag: UnsafeMutablePointer<Int32>
    private let meterHasProcessedFlag: UnsafeMutablePointer<Int32>

    public init(
        trackKey: String,
        chain: MumboAudioUnitDSPChain,
        secondaryChain: MumboAudioUnitDSPChain? = nil,
        monitorTapChain: MumboAudioUnitDSPChain? = nil,
        localLoopbackRingBuffer: MumboLockFreeMonitorRingBuffer? = nil,
        audioGate: MumboInStreamAudioGate? = nil,
        healthTracker: MumboAudioCallbackHealthTracker? = nil
    ) {
        self.trackKey = trackKey
        self.chain = chain
        self.secondaryChain = secondaryChain
        self.monitorTapChain = monitorTapChain
        self.localLoopbackRingBuffer = localLoopbackRingBuffer
        self.audioGate = audioGate
        self.healthTracker = healthTracker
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
        meterRMSBits = .allocate(capacity: 1)
        meterRMSBits.initialize(to: 0)
        meterPeakBits = .allocate(capacity: 1)
        meterPeakBits.initialize(to: 0)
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
        meterRMSBits.deinitialize(count: 1)
        meterRMSBits.deallocate()
        meterPeakBits.deinitialize(count: 1)
        meterPeakBits.deallocate()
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

    /// Clears cached meter values on teardown/disconnect so stale levels never bleed across sessions.
    public func resetMeter() {
        MumboLockFreeAtomics.storeFloat(0.0, to: meterRMSBits)
        MumboLockFreeAtomics.storeFloat(0.0, to: meterPeakBits)
        MumboLockFreeAtomics.storeInt32(0, to: meterFrameCount)
        MumboLockFreeAtomics.storeBool(false, to: meterGateOpenFlag)
        MumboLockFreeAtomics.storeBool(false, to: meterHasProcessedFlag)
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

        chain.processInPlace(channels: channelPointerStorage, channelCount: safeChannels, frameCount: frames)

        let clampedFrames = Int32(max(0, min(Int(Int32.max), frames)))
        if isInputTrack, let audioGate {
            let currentRate = Int(max(8_000, MumboLockFreeAtomics.loadInt32(sampleRateAtomic)))
            audioGate.processInPlace(
                channels: channelPointerStorage,
                channelCount: safeChannels,
                frameCount: frames,
                sampleRateHz: currentRate,
                sampleScale: MumboAudioDSPHelpers.int16ToUnit
            )
            // Reuse the gate's single-pass atomic RMS/peak computation (zero double-scan, zero lock/alloc/ObjC).
            let gateSnap = audioGate.meterSnapshot()
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.rawInputRMS)), to: meterRMSBits)
            MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, gateSnap.rawInputPeak)), to: meterPeakBits)
            MumboLockFreeAtomics.storeInt32(clampedFrames, to: meterFrameCount)
            MumboLockFreeAtomics.storeBool(gateSnap.isGateOpen, to: meterGateOpenFlag)
            if !MumboLockFreeAtomics.loadBool(meterHasProcessedFlag) {
                MumboLockFreeAtomics.storeBool(true, to: meterHasProcessedFlag)
            }
        } else {
            if let secondaryChain {
                secondaryChain.processInPlace(channels: channelPointerStorage, channelCount: safeChannels, frameCount: frames)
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
                sendGain: gain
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
/// `[AVAudioUnit]` chains, dry/wet mix values, stage gains, and validated `TrackSendRoute`s
/// into LiveKit's 4 fixed rack tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`).
public final class LiveKitAudioRackBridge: @unchecked Sendable {
    public static let shared = LiveKitAudioRackBridge()

    public let inputChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.input.rawKey)
    public let sidetoneChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.sidetone.rawKey)
    public let masterBus1Chain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.masterBus1.rawKey)
    public let masterBus2Chain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.masterBus2.rawKey)
    public let inputGate = MumboInStreamAudioGate(mode: .vad)
    public let localLoopbackRingBuffer = MumboLockFreeMonitorRingBuffer(capacityFrames: 16_384, maxChannels: 2)
    public let healthTracker = MumboAudioCallbackHealthTracker()

    /// Backwards-compatible alias for the primary master bus (`masterBus1`).
    public var masterBusChain: MumboAudioUnitDSPChain { masterBus1Chain }

    private lazy var inputProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.input.rawKey,
        chain: inputChain,
        monitorTapChain: sidetoneChain,
        localLoopbackRingBuffer: localLoopbackRingBuffer,
        audioGate: inputGate,
        healthTracker: healthTracker
    )
    private lazy var masterBusProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.masterBus1.rawKey,
        chain: masterBus1Chain,
        secondaryChain: masterBus2Chain,
        audioGate: nil,
        healthTracker: healthTracker
    )

    // Control-thread synchronization only (never acquired on audio callback threads).
    private let lock = NSLock()
    private let controlQueue = DispatchQueue(label: "com.mumbo.audioRack.control", qos: .utility)
    private var maintenanceTimer: DispatchSourceTimer?
    private var _isAttached = false
    private var _isSafeModeEnabled = false
    private var _onAutoBypassed: (@Sendable (String, String) -> Void)?
    private var _activeRoutes: [TrackSendRoute] = []
    private var _sidetoneEnabled = false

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
            lock.unlock()
            if newValue {
                clearAllChains()
                detachProcessors()
            }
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

    /// Synchronizes validated send routes.
    ///
    /// Enforces both structural invariants:
    /// - `sidetone` only taps `input` `.audio` sends (never mutates uplink capture buffer).
    /// - Master Buses (`masterBus1`, `masterBus2`) never re-mix upstream sends (prevents comb filtering).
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

        lock.lock()
        _activeRoutes = sanitized
        _sidetoneEnabled = activeSidetone != nil
        lock.unlock()
    }

    /// Attaches LiveKit audio processing delegates only when joining a voice room (and Safe Mode is off).
    public func attachProcessors() {
        lock.lock()
        guard !_isSafeModeEnabled, !_isAttached else {
            lock.unlock()
            return
        }
        _isAttached = true
        lock.unlock()

        AudioManager.shared.capturePostProcessingDelegate = inputProcessor
        AudioManager.shared.renderPreProcessingDelegate = masterBusProcessor
        startMaintenanceTimer()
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
        inputProcessor.resetMeter()
        masterBusProcessor.resetMeter()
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
        inputProcessor.setLocalLoopback(enabled: false, gain: 0.0, muted: true)
        inputProcessor.setUplinkPaused(false)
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
    }

    /// Real-time lock-free input PCM telemetry from the capture post-processing delegate.
    public func inputLevelSnapshot() -> MumboAudioLevelSnapshot {
        inputProcessor.meterSnapshot()
    }

    /// Real-time lock-free output PCM telemetry from the render pre-processing delegate.
    public func outputLevelSnapshot() -> MumboAudioLevelSnapshot {
        masterBusProcessor.meterSnapshot()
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
            masterBus2Enabled: master2Meter.activePluginCount > 0
        )
    }

    private func startMaintenanceTimer() {
        lock.lock()
        maintenanceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.drainAutoBypassEvents()
            self?.reclaimRetiredSnapshots()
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
