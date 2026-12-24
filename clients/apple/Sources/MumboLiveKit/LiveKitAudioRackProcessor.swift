import AVFoundation
import Foundation
import LiveKit
import MumboCore

/// LiveKit `AudioCustomProcessingDelegate` wrapping a real-time safe `MumboAudioUnitDSPChain`.
public final class LiveKitAudioRackProcessor: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
    public let trackKey: String
    public let chain: MumboAudioUnitDSPChain
    public let audioGate: MumboInStreamAudioGate?
    public let healthTracker: MumboAudioCallbackHealthTracker?

    private let isInputTrack: Bool
    private var sampleRateHz: Int = 48_000
    private var channelPointers: [UnsafeMutablePointer<Float>] = []

    public init(
        trackKey: String,
        chain: MumboAudioUnitDSPChain,
        audioGate: MumboInStreamAudioGate? = nil,
        healthTracker: MumboAudioCallbackHealthTracker? = nil
    ) {
        self.trackKey = trackKey
        self.chain = chain
        self.audioGate = audioGate
        self.healthTracker = healthTracker
        self.isInputTrack = (trackKey == MumboTrackKey.input.rawKey)
        super.init()
    }

    public var audioProcessingName: String {
        "mumbo_au_rack_\(trackKey)"
    }

    public func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        let clamped = max(1, min(2, channels))
        self.sampleRateHz = max(8_000, sampleRateHz)
        channelPointers = []
        channelPointers.reserveCapacity(clamped)
        chain.configure(sampleRate: sampleRateHz, channels: clamped, maxFrames: max(1_024, sampleRateHz / 25))
    }

    public func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        defer {
            // Lock-free, zero-allocation, zero-ObjC timestamp stamp.
            // Silent frames also update health timestamps so silence is never mistaken for a stall.
            if let healthTracker {
                if isInputTrack {
                    healthTracker.recordInputCallback()
                } else {
                    healthTracker.recordOutputCallback()
                }
            }
        }

        let channels = audioBuffer.channels
        let frames = audioBuffer.frames
        guard channels > 0, frames > 0 else { return }

        if channelPointers.count != channels {
            channelPointers = (0..<channels).map { audioBuffer.rawBuffer(forChannel: $0) }
        } else {
            for ch in 0..<channels {
                channelPointers[ch] = audioBuffer.rawBuffer(forChannel: ch)
            }
        }

        channelPointers.withUnsafeBufferPointer { bufferPtr in
            guard let base = bufferPtr.baseAddress else { return }
            chain.processInPlace(channels: base, channelCount: channels, frameCount: frames)
            if isInputTrack, let audioGate {
                audioGate.processInPlace(
                    channels: base,
                    channelCount: channels,
                    frameCount: frames,
                    sampleRateHz: sampleRateHz,
                    sampleScale: 1.0 / 32_768.0
                )
            }
        }
    }

    public func audioProcessingRelease() {
        channelPointers.removeAll()
    }
}

/// Decouples `MumboUI/AudioPluginRackManager` from `LiveKit` imports while pushing active
/// `[AVAudioUnit]` chains and stage gains straight into LiveKit's capture & render delegates.
public final class LiveKitAudioRackBridge: @unchecked Sendable {
    public static let shared = LiveKitAudioRackBridge()

    public let inputChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.input.rawKey)
    public let masterBusChain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.masterBus.rawKey)
    public let inputGate = MumboInStreamAudioGate(mode: .vad)
    public let healthTracker = MumboAudioCallbackHealthTracker()

    private lazy var inputProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.input.rawKey,
        chain: inputChain,
        audioGate: inputGate,
        healthTracker: healthTracker
    )
    private lazy var masterBusProcessor = LiveKitAudioRackProcessor(
        trackKey: MumboTrackKey.masterBus.rawKey,
        chain: masterBusChain,
        audioGate: nil,
        healthTracker: healthTracker
    )

    private let lock = NSLock()
    private var _isAttached = false
    private var _isSafeModeEnabled = false
    private var _onAutoBypassed: (@Sendable (String, String) -> Void)?

    private init() {
        let forwardBypass: @Sendable (String, String) -> Void = { [weak self] trackKey, pluginID in
            guard let self else { return }
            self.lock.lock()
            let handler = self._onAutoBypassed
            self.lock.unlock()
            handler?(trackKey, pluginID)
        }
        inputChain.setAutoBypassHandler(forwardBypass)
        masterBusChain.setAutoBypassHandler(forwardBypass)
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
                detachProcessors()
            }
        }
    }

    public func setAutoBypassHandler(_ handler: (@Sendable (String, String) -> Void)?) {
        lock.lock()
        _onAutoBypassed = handler
        lock.unlock()
    }

    /// Updates the AU chain for `"input"` or `"masterBus"`. Safe to call before or during a call.
    public func syncTrack(trackKey: String, audioUnits: [AVAudioUnit], stageGains: [Float], pluginIDs: [String] = []) {
        if trackKey == MumboTrackKey.input.rawKey {
            inputChain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs)
        } else if trackKey == MumboTrackKey.masterBus.rawKey {
            masterBusChain.updateChain(audioUnits: audioUnits, stageGains: stageGains, pluginIDs: pluginIDs)
        }
    }

    /// Attaches LiveKit audio processing delegates only when joining a voice room (and safe mode is off).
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

        AudioManager.shared.capturePostProcessingDelegate = nil
        AudioManager.shared.renderPreProcessingDelegate = nil
    }

    public func meterSnapshot() -> MumboAudioRackMeterSnapshot {
        let inputMeter = inputChain.meterReading()
        let masterMeter = masterBusChain.meterReading()
        return MumboAudioRackMeterSnapshot(
            inputRMS: inputMeter.rms,
            inputPeak: inputMeter.peak,
            outputRMS: masterMeter.rms,
            outputPeak: masterMeter.peak,
            activeInputPlugins: inputMeter.activePluginCount,
            activeMasterPlugins: masterMeter.activePluginCount,
            sampleRateHz: inputMeter.sampleRateHz,
            bufferFrames: inputMeter.bufferFrames
        )
    }
}
