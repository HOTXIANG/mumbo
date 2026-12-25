import Foundation

/// Channel-level audio quality and resilience preset aligned with `protocol/openapi.yaml`.
/// Defaults to `.voice` for backward compatibility.
public enum ChannelAudioProfile: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case voice
    case lowBandwidth = "low_bandwidth"
    case musicHiFi = "music_hifi"

    public static let `default`: ChannelAudioProfile = .voice

    public var displayName: String {
        switch self {
        case .voice: "Voice"
        case .lowBandwidth: "Low Bandwidth"
        case .musicHiFi: "Music Hi-Fi"
        }
    }

    /// Preset encoding and capture recommendations for this profile.
    public var preset: AudioProfilePreset {
        switch self {
        case .voice:
            return AudioProfilePreset(
                profile: .voice,
                maxBitrateBps: 32_000,
                stereo: false,
                dtx: true,
                red: true,
                inBandFEC: true,
                sampleRateHz: AudioProfilePreset.defaultSampleRateHz,
                recommendedAEC: true,
                recommendedNS: true,
                recommendedAGC: true,
                noiseCancellationMode: .webrtcNS
            )
        case .lowBandwidth:
            return AudioProfilePreset(
                profile: .lowBandwidth,
                maxBitrateBps: 12_000,
                stereo: false,
                dtx: true,
                red: true,
                inBandFEC: true,
                sampleRateHz: AudioProfilePreset.defaultSampleRateHz,
                recommendedAEC: true,
                recommendedNS: true,
                recommendedAGC: true,
                noiseCancellationMode: .webrtcNS
            )
        case .musicHiFi:
            return AudioProfilePreset(
                profile: .musicHiFi,
                maxBitrateBps: 256_000,
                stereo: true,
                dtx: false,
                red: true,
                inBandFEC: true,
                sampleRateHz: AudioProfilePreset.defaultSampleRateHz,
                recommendedAEC: false,
                recommendedNS: false,
                recommendedAGC: false,
                noiseCancellationMode: .none
            )
        }
    }

    /// Default client-side `AudioProcessingConfig` derived from this profile preset.
    public var defaultProcessingConfig: AudioProcessingConfig {
        AudioProcessingConfig.preset(self)
    }
}

/// Noise cancellation operating mode available on OSS self-hosted deployments.
/// Enhanced Krisp NC/BVC is a LiveKit Cloud-only licensed feature and is not
/// required by any mode here.
public enum NoiseCancellationMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Disable noise suppression (recommended for `music_hifi` / DAW audio racks).
    case none
    /// Use built-in WebRTC / platform noise suppression (OSS default for voice).
    case webrtcNS = "webrtc_ns"
    /// Route capture audio through an optional client-side `NoiseCancellationProvider` plugin.
    case pluginOptional = "plugin_optional"

    public var isAvailableInOSS: Bool { true }
    public var requiresCloudLicense: Bool { false }
}

/// Explicit boundary metadata describing OSS vs LiveKit Cloud noise cancellation capabilities.
public struct NoiseCancellationCapabilities: Equatable, Sendable {
    public let supportsWebRTCNS: Bool
    public let supportsCustomPlugin: Bool
    public let supportsKrispCloudNC: Bool

    public init(
        supportsWebRTCNS: Bool,
        supportsCustomPlugin: Bool,
        supportsKrispCloudNC: Bool
    ) {
        self.supportsWebRTCNS = supportsWebRTCNS
        self.supportsCustomPlugin = supportsCustomPlugin
        self.supportsKrispCloudNC = supportsKrispCloudNC
    }

    public static let ossDefault = NoiseCancellationCapabilities(
        supportsWebRTCNS: true,
        supportsCustomPlugin: true,
        supportsKrispCloudNC: false
    )

    public static let krispCloudOnlyNotice =
        "Krisp NC/BVC is a LiveKit Cloud-only licensed feature and is not bundled with OSS self-hosted LiveKit SFU."
}

/// Wire-compatible preset description returned by `JoinTokenResponse.audio_preset`.
public struct AudioProfilePreset: Codable, Equatable, Hashable, Sendable {
    public static let defaultSampleRateHz = 48_000
    public static let minOpusBitrateBps = 12_000
    public static let maxOpusBitrateBps = 510_000

    public let profile: ChannelAudioProfile
    public let maxBitrateBps: Int
    public let stereo: Bool
    public let dtx: Bool
    public let red: Bool
    public let inBandFEC: Bool
    public let sampleRateHz: Int
    public let recommendedAEC: Bool
    public let recommendedNS: Bool
    /// Mumbo's post-VAD AGC preference (WebRTC pre-VAD capture AGC is always disabled).
    public let recommendedAGC: Bool
    public let noiseCancellationMode: NoiseCancellationMode

    /// Mirrors LiveKit's `TF_NO_DTX` audio track feature flag when DTX is disabled.
    public var disableDTX: Bool { !dtx }

    enum CodingKeys: String, CodingKey {
        case profile
        case maxBitrateBps = "max_bitrate_bps"
        case stereo
        case dtx
        case red
        case inBandFEC = "in_band_fec"
        case sampleRateHz = "sample_rate_hz"
        case recommendedAEC = "recommended_aec"
        case recommendedNS = "recommended_ns"
        case recommendedAGC = "recommended_agc"
        case noiseCancellationMode = "noise_cancellation_mode"
    }

    public init(
        profile: ChannelAudioProfile,
        maxBitrateBps: Int,
        stereo: Bool,
        dtx: Bool,
        red: Bool,
        inBandFEC: Bool = true,
        sampleRateHz: Int = defaultSampleRateHz,
        recommendedAEC: Bool,
        recommendedNS: Bool,
        recommendedAGC: Bool,
        noiseCancellationMode: NoiseCancellationMode
    ) {
        self.profile = profile
        self.maxBitrateBps = max(Self.minOpusBitrateBps, min(Self.maxOpusBitrateBps, maxBitrateBps))
        self.stereo = stereo
        self.dtx = dtx
        self.red = red
        self.inBandFEC = inBandFEC
        self.sampleRateHz = sampleRateHz
        self.recommendedAEC = recommendedAEC
        self.recommendedNS = recommendedNS
        self.recommendedAGC = recommendedAGC
        self.noiseCancellationMode = noiseCancellationMode
    }
}

/// LiveKit-independent audio capture, encoding, and noise cancellation configuration.
public struct AudioProcessingConfig: Codable, Equatable, Hashable, Sendable {
    public var profile: ChannelAudioProfile
    public var noiseCancellationMode: NoiseCancellationMode
    public var echoCancellation: Bool
    public var noiseSuppression: Bool
    /// Mumbo's post-VAD automatic gain control preference.
    /// WebRTC pre-VAD capture-side AGC is unconditionally disabled by
    /// `LiveKitAudioProfileMapper` so VAD always sees an un-pumped signal.
    public var autoGainControl: Bool
    public var highpassFilter: Bool
    public var maxBitrateBps: Int
    public var stereo: Bool
    public var dtx: Bool
    public var red: Bool

    /// Mirrors LiveKit's `TF_NO_DTX` track feature flag.
    public var disableDTX: Bool { !dtx }

    /// Whether built-in WebRTC noise suppression should be enabled during capture.
    /// Automatically bypassed when `noiseCancellationMode` is `.none` or `.pluginOptional`.
    public var effectiveWebRTCNoiseSuppression: Bool {
        noiseCancellationMode == .webrtcNS && noiseSuppression
    }

    /// Whether Mumbo's post-VAD AGC stage should run.
    /// Automatically bypassed in `.musicHiFi` mode to preserve full dynamic range.
    public var effectivePostVADAGC: Bool {
        profile != .musicHiFi && autoGainControl
    }

    /// True when the configuration preserves full musical dynamic range and stereo path
    /// without conflicting with a DAW AUv3 plugin rack.
    public var isDAWSafe: Bool {
        !dtx && !effectiveWebRTCNoiseSuppression && !autoGainControl && stereo
    }

    public init(
        profile: ChannelAudioProfile = .voice,
        noiseCancellationMode: NoiseCancellationMode = .webrtcNS,
        echoCancellation: Bool = true,
        noiseSuppression: Bool = true,
        autoGainControl: Bool = true,
        highpassFilter: Bool = false,
        maxBitrateBps: Int = 32_000,
        stereo: Bool = false,
        dtx: Bool = true,
        red: Bool = true
    ) {
        self.profile = profile
        self.noiseCancellationMode = noiseCancellationMode
        self.echoCancellation = echoCancellation
        self.noiseSuppression = noiseSuppression
        self.autoGainControl = autoGainControl
        self.highpassFilter = highpassFilter
        self.maxBitrateBps = max(
            AudioProfilePreset.minOpusBitrateBps,
            min(AudioProfilePreset.maxOpusBitrateBps, maxBitrateBps)
        )
        self.stereo = stereo
        self.dtx = dtx
        self.red = red
    }

    /// Builds a configuration from a `ChannelAudioProfile` preset, with an optional NC mode override.
    public static func preset(
        _ profile: ChannelAudioProfile,
        noiseCancellationMode: NoiseCancellationMode? = nil
    ) -> AudioProcessingConfig {
        let p = profile.preset
        let mode = noiseCancellationMode ?? p.noiseCancellationMode
        let nsEnabled: Bool = {
            if mode == .webrtcNS {
                return noiseCancellationMode == nil ? p.recommendedNS : true
            }
            return false
        }()
        return AudioProcessingConfig(
            profile: p.profile,
            noiseCancellationMode: mode,
            echoCancellation: p.recommendedAEC,
            noiseSuppression: nsEnabled,
            autoGainControl: p.recommendedAGC,
            highpassFilter: false,
            maxBitrateBps: p.maxBitrateBps,
            stereo: p.stereo,
            dtx: p.dtx,
            red: p.red
        )
    }

    /// Builds a configuration from an explicit server-supplied `AudioProfilePreset`.
    public static func from(
        preset p: AudioProfilePreset,
        noiseCancellationMode: NoiseCancellationMode? = nil
    ) -> AudioProcessingConfig {
        let mode = noiseCancellationMode ?? p.noiseCancellationMode
        let nsEnabled: Bool = {
            if mode == .webrtcNS {
                return noiseCancellationMode == nil ? p.recommendedNS : true
            }
            return false
        }()
        return AudioProcessingConfig(
            profile: p.profile,
            noiseCancellationMode: mode,
            echoCancellation: p.recommendedAEC,
            noiseSuppression: nsEnabled,
            autoGainControl: p.recommendedAGC,
            highpassFilter: false,
            maxBitrateBps: p.maxBitrateBps,
            stereo: p.stereo,
            dtx: p.dtx,
            red: p.red
        )
    }

    /// Returns a copy with `maxBitrateBps` clamped to the valid Opus range.
    public func normalized() -> AudioProcessingConfig {
        AudioProcessingConfig(
            profile: profile,
            noiseCancellationMode: noiseCancellationMode,
            echoCancellation: echoCancellation,
            noiseSuppression: noiseSuppression,
            autoGainControl: autoGainControl,
            highpassFilter: highpassFilter,
            maxBitrateBps: maxBitrateBps,
            stereo: stereo,
            dtx: dtx,
            red: red
        )
    }

    /// Whether switching from `self` to `other` requires updating LiveKit publish options
    /// (`maxBitrateBps`, `dtx`, or `red`).
    public func requiresRepublish(comparedTo other: AudioProcessingConfig) -> Bool {
        maxBitrateBps != other.maxBitrateBps || dtx != other.dtx || red != other.red
    }

    /// Resolves the effective configuration when connecting with a `JoinTokenResponse`.
    /// When the server supplies an explicit `audioPreset` or `audioProfile`, that channel
    /// preset becomes the baseline; otherwise the caller's existing config is preserved.
    public func resolved(for joinToken: JoinTokenResponse) -> AudioProcessingConfig {
        if let preset = joinToken.audioPreset {
            let preservedPluginMode: NoiseCancellationMode? =
                (noiseCancellationMode == .pluginOptional) ? .pluginOptional : nil
            return .from(preset: preset, noiseCancellationMode: preservedPluginMode)
        }
        if let profile = joinToken.audioProfile {
            let preservedPluginMode: NoiseCancellationMode? =
                (noiseCancellationMode == .pluginOptional) ? .pluginOptional : nil
            return .preset(profile, noiseCancellationMode: preservedPluginMode)
        }
        return normalized()
    }
}

/// Pluggable, LiveKit-independent noise cancellation plugin boundary.
/// Implementations must be safe to call on real-time audio capture buffers and
/// must clearly report `isCloudOnly` so OSS builds never hard-depend on Krisp.
public protocol NoiseCancellationProvider: AnyObject, Sendable {
    var providerID: String { get }
    var displayName: String { get }
    /// True for LiveKit Cloud-only licensed providers (e.g., Krisp NC/BVC).
    var isCloudOnly: Bool { get }
    /// True when the provider is licensed/initialized and ready to process audio locally.
    var isAvailable: Bool { get }

    func prepare(sampleRateHz: Int, channels: Int) throws
    func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    )
    func reset()
}

/// Default zero-dependency pass-through provider used in OSS builds when no
/// custom noise cancellation plugin is installed.
public final class NoOpNoiseCancellationProvider: NoiseCancellationProvider, @unchecked Sendable {
    public let providerID = "mumbo.nc.noop"
    public let displayName = "Bypass (No-Op)"
    public let isCloudOnly = false
    public let isAvailable = true

    public init() {}

    public func prepare(sampleRateHz: Int, channels: Int) throws {}

    public func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) {}

    public func reset() {}
}
