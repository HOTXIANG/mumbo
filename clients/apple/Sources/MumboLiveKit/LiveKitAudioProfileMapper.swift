import Foundation
import LiveKit
import MumboCore

extension AudioProcessingConfig {
    var supportsMicrophoneAdaptation: Bool { profile == .voice && !stereo }
}

/// Stateless mapping from Mumbo's LiveKit-independent `AudioProcessingConfig`
/// into LiveKit Swift SDK v2 audio capture, processing, publish, and room options.
///
/// OSS / Cloud Boundary:
/// - Does NOT import or hard-depend on LiveKit Cloud Krisp / BVC.
/// - WebRTC pre-VAD capture-side `autoGainControl` is unconditionally forced to `false`
///   so capture AGC never attenuates continuous speech below the VAD threshold or pumps
///   gain during silence; Mumbo applies speech-only post-VAD AGC inside `MumboInStreamAudioGate`.
/// - `music_hifi` disables DTX (emitting LiveKit `TF_NO_DTX`), sets high-bitrate
///   Opus encoding (`256 kbps`, ceiling `510 kbps`), enables RED, and bypasses
///   voice NS/AGC to remain safe alongside a DAW AUv3 rack.
public enum LiveKitAudioProfileMapper {
    private static func processingModes(
        preferNonDuckingVoiceMode: Bool
    ) -> (
        echoCancellation: EchoCancellationMode,
        autoGainControl: AutoGainControlMode,
        noiseSuppression: NoiseSuppressionMode,
        highpassFilter: HighpassFilterMode
    ) {
        if preferNonDuckingVoiceMode {
            return (.software, .software, .software, .software)
        }
        return (.automatic, .automatic, .automatic, .automatic)
    }

    public static func makeAudioProcessingOptions(from config: AudioProcessingConfig) -> AudioProcessingOptions {
        let modes = processingModes(preferNonDuckingVoiceMode: config.preferNonDuckingVoiceMode)
        return AudioProcessingOptions(
            echoCancellation: config.echoCancellation,
            autoGainControl: false,
            noiseSuppression: config.effectiveWebRTCNoiseSuppression,
            highpassFilter: config.highpassFilter,
            echoCancellationMode: modes.echoCancellation,
            autoGainControlMode: modes.autoGainControl,
            noiseSuppressionMode: modes.noiseSuppression,
            highpassFilterMode: modes.highpassFilter
        )
    }

    public static func makeCaptureOptions(from config: AudioProcessingConfig) -> AudioCaptureOptions {
        let modes = processingModes(preferNonDuckingVoiceMode: config.preferNonDuckingVoiceMode)
        return AudioCaptureOptions(
            echoCancellation: config.echoCancellation,
            autoGainControl: false,
            noiseSuppression: config.effectiveWebRTCNoiseSuppression,
            highpassFilter: config.highpassFilter,
            typingNoiseDetection: false,
            echoCancellationMode: modes.echoCancellation,
            autoGainControlMode: modes.autoGainControl,
            noiseSuppressionMode: modes.noiseSuppression,
            highpassFilterMode: modes.highpassFilter
        )
    }

    /// Hybrid Apple `VoiceProcessingIO` (VPIO) capture options for ADR 0006 neural 3A / BVC tiers.
    /// Keeps linear AEC active for non-Hi-Res voice tiers, disables WebRTC NS when a neural NS tier
    /// is active (`.pluginOptional`), selects `.software` when non-ducking mode is preferred, and
    /// unconditionally keeps WebRTC pre-VAD capture AGC `false`.
    public static func makeHybridVPIOCaptureOptions(from config: AudioProcessingConfig) -> AudioCaptureOptions {
        let isBypassed = config.profile == .musicHiFi || config.voiceEnhancementTier == .off
        let linearAEC = !isBypassed && config.echoCancellation && config.voiceEnhancementTier.usesLinearAEC
        let webRTCNS = !isBypassed && config.effectiveWebRTCNoiseSuppression && config.voiceEnhancementTier.usesWebRTCNoiseSuppression
        let modes = processingModes(preferNonDuckingVoiceMode: config.preferNonDuckingVoiceMode)
        return AudioCaptureOptions(
            echoCancellation: linearAEC,
            autoGainControl: false,
            noiseSuppression: webRTCNS,
            highpassFilter: !isBypassed && config.highpassFilter,
            typingNoiseDetection: false,
            echoCancellationMode: modes.echoCancellation,
            autoGainControlMode: modes.autoGainControl,
            noiseSuppressionMode: modes.noiseSuppression,
            highpassFilterMode: modes.highpassFilter
        )
    }

    /// Returns the effective target Opus bitrate clamped to `[12_000, 510_000]` bps
    /// and respecting an optional lower channel policy ceiling.
    public static func effectiveBitrateBps(
        for config: AudioProcessingConfig,
        policyCeilingBps: Int? = nil
    ) -> Int {
        let clamped = min(
            AudioProfilePreset.clampBitrateBps(config.maxBitrateBps),
            config.profile.policyMaxBitrateBps
        )
        if let policyCeilingBps {
            return min(clamped, AudioProfilePreset.clampBitrateBps(policyCeilingBps))
        }
        return clamped
    }

    /// Note: LiveKit Swift SDK v2 `AudioPublishOptions` has no explicit `stereo`
    /// parameter; the SDK's `mungeOpusStereoForAllAudio` only declares `stereo=1`
    /// on the receive side for single-PC offers. Actual stereo uplink depends on
    /// dual-channel capture and `sprop-stereo=1` / Opus SDP negotiation.
    /// When `config.dtx == false`, LiveKit emits `TF_NO_DTX` on publish.
    public static func makePublishOptions(
        from config: AudioProcessingConfig,
        streamName: String? = nil,
        policyCeilingBps: Int? = nil
    ) -> AudioPublishOptions {
        let clampedBitrate = effectiveBitrateBps(for: config, policyCeilingBps: policyCeilingBps)
        return AudioPublishOptions(
            encoding: AudioEncoding(maxBitrate: clampedBitrate),
            dtx: config.dtx,
            red: config.red,
            streamName: streamName
        )
    }

    /// Apply a recent path hint only at an actual speech microphone publish.
    /// Room-wide defaults also serve screen-share audio and must stay independent.
    static func makeMicrophonePublishOptions(
        from config: AudioProcessingConfig,
        policyCeilingBps: Int?,
        uplink: MicrophoneUplinkPolicy,
        nowNs: UInt64
    ) -> AudioPublishOptions {
        let ceiling = effectiveBitrateBps(for: config, policyCeilingBps: policyCeilingBps)
        let limit = config.supportsMicrophoneAdaptation
            ? uplink.limitBps(ceiling: ceiling, nowNs: nowNs)
            : ceiling
        return makePublishOptions(from: config, policyCeilingBps: limit)
    }

    public static func makeRoomOptions(
        from config: AudioProcessingConfig,
        policyCeilingBps: Int? = nil
    ) -> RoomOptions {
        RoomOptions(
            defaultAudioCaptureOptions: makeCaptureOptions(from: config),
            defaultAudioPublishOptions: makePublishOptions(from: config, policyCeilingBps: policyCeilingBps)
        )
    }

    public static func canAttachNoiseCancellationProvider(
        _ provider: (any NoiseCancellationProvider)?,
        for config: AudioProcessingConfig
    ) -> Bool {
        guard config.noiseCancellationMode == .pluginOptional,
              let provider,
              !provider.isCloudOnly,
              provider.isAvailable else {
            return false
        }
        return true
    }
}

/// Composes an optional client-side `NoiseCancellationProvider` in front of any
/// existing `AudioCustomProcessingDelegate` (such as `LiveKitAudioRackBridge`'s
/// DAW AUv3 rack processor) without modifying `LiveKitAudioRackProcessor.swift`.
public final class LiveKitNoiseCancellationProcessor: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
    public let provider: any NoiseCancellationProvider
    public let downstream: (any AudioCustomProcessingDelegate)?

    private var channelPointers: [UnsafeMutablePointer<Float>] = []

    public init(
        provider: any NoiseCancellationProvider,
        downstream: (any AudioCustomProcessingDelegate)? = nil
    ) {
        self.provider = provider
        self.downstream = downstream
        super.init()
    }

    public var audioProcessingName: String {
        "mumbo_nc_\(provider.providerID)"
    }

    public func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        let clamped = max(1, min(2, channels))
        channelPointers = []
        channelPointers.reserveCapacity(clamped)
        try? provider.prepare(sampleRateHz: sampleRateHz, channels: clamped)
        downstream?.audioProcessingInitialize(sampleRate: sampleRateHz, channels: channels)
    }

    public func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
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
            provider.processInPlace(channels: base, channelCount: channels, frameCount: frames)
        }

        downstream?.audioProcessingProcess(audioBuffer: audioBuffer)
    }

    public func audioProcessingRelease() {
        channelPointers.removeAll()
        provider.reset()
        downstream?.audioProcessingRelease()
    }
}
