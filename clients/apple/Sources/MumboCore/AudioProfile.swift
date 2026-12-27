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
                maxBitrateBps: AudioProfilePreset.defaultVoiceBitrateBps,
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

    /// Maximum client-selectable Opus bitrate allowed by this channel profile policy.
    /// `low_bandwidth` caps at its preset ceiling (`12 kbps`), while `voice` and `music_hifi`
    /// allow user adjustment up to the RFC 6716 Opus ceiling (`510 kbps`).
    public var policyMaxBitrateBps: Int {
        switch self {
        case .lowBandwidth:
            return preset.maxBitrateBps
        case .voice, .musicHiFi:
            return AudioProfilePreset.maxOpusBitrateBps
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
    public static let defaultVoiceBitrateBps = 128_000
    public static let maxOpusBitrateBps = 510_000
    public static let supportedBitrateTiersBps: [Int] = [
        32_000, 64_000, 96_000, 128_000, 192_000, 256_000, 320_000, 510_000
    ]

    public static func clampBitrateBps(_ raw: Int) -> Int {
        max(minOpusBitrateBps, min(maxOpusBitrateBps, raw))
    }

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

    /// Effective policy ceiling when applying a user-selected target bitrate.
    /// Respects `low_bandwidth` caps and any server-supplied ceiling lower than the profile default;
    /// otherwise allows adjustment up to `maxOpusBitrateBps` (`510_000` bps).
    public var policyMaxBitrateBps: Int {
        let clamped = Self.clampBitrateBps(maxBitrateBps)
        if profile == .lowBandwidth { return profile.policyMaxBitrateBps }
        if clamped < profile.preset.maxBitrateBps {
            return clamped
        }
        return Self.maxOpusBitrateBps
    }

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

public extension JoinTokenResponse {
    /// A conflicting or oversized preset cannot relax a low-bandwidth room.
    /// Missing policy fields leave the caller's existing configuration intact.
    var resolvedAudioPreset: AudioProfilePreset? {
        if audioProfile == .lowBandwidth, audioPreset?.profile != .lowBandwidth {
            return ChannelAudioProfile.lowBandwidth.preset
        }
        return audioPreset ?? audioProfile?.preset
    }
}

/// Resolved per-component audio processing backend reported by the media engine.
public enum AudioProcessingBackendImplementation: String, Codable, Equatable, Hashable, Sendable {
    case unknown
    case disabled
    case software
    case platform
    case softwareAndPlatform = "software_and_platform"
}

/// High-level summary of the active voice processing backend for truthful UI display.
public enum AudioProcessingBackendSummary: String, Codable, Equatable, Hashable, Sendable {
    case bypassed
    case softwareAEC3 = "software_aec3"
    case platformVPIO = "platform_vpio"
    case hybridSoftwareAndPlatform = "hybrid_software_and_platform"
    case unknown
}

/// Redacted, read-only snapshot of the live audio processing backend reported by
/// `LiveKit.AudioManager` while connected to a voice session.
public struct AudioProcessingBackendStatus: Codable, Equatable, Hashable, Sendable {
    public let isPlatformVoiceProcessingAllowed: Bool
    public let echoCancellation: AudioProcessingBackendImplementation
    public let noiseSuppression: AudioProcessingBackendImplementation
    public let autoGainControl: AudioProcessingBackendImplementation
    public let highpassFilter: AudioProcessingBackendImplementation
    public let isPlatformVPIOActive: Bool
    public let isPlatformVPIOBypassed: Bool

    public init(
        isPlatformVoiceProcessingAllowed: Bool,
        echoCancellation: AudioProcessingBackendImplementation = .unknown,
        noiseSuppression: AudioProcessingBackendImplementation = .unknown,
        autoGainControl: AudioProcessingBackendImplementation = .unknown,
        highpassFilter: AudioProcessingBackendImplementation = .unknown,
        isPlatformVPIOActive: Bool = false,
        isPlatformVPIOBypassed: Bool = false
    ) {
        self.isPlatformVoiceProcessingAllowed = isPlatformVoiceProcessingAllowed
        self.echoCancellation = echoCancellation
        self.noiseSuppression = noiseSuppression
        self.autoGainControl = autoGainControl
        self.highpassFilter = highpassFilter
        self.isPlatformVPIOActive = isPlatformVPIOActive
        self.isPlatformVPIOBypassed = isPlatformVPIOBypassed
    }

    /// True whenever Apple system Voice Processing I/O (VPIO) is active or part of the effective pipeline.
    public var usesPlatformVPIO: Bool {
        (isPlatformVPIOActive && !isPlatformVPIOBypassed)
            || echoCancellation == .platform
            || echoCancellation == .softwareAndPlatform
            || noiseSuppression == .platform
            || noiseSuppression == .softwareAndPlatform
    }

    /// Truthful high-level verdict: never reports pure software AEC3 while platform VPIO is active.
    public var resolvedSummary: AudioProcessingBackendSummary {
        if echoCancellation == .softwareAndPlatform || noiseSuppression == .softwareAndPlatform {
            return .hybridSoftwareAndPlatform
        }
        if usesPlatformVPIO {
            return .platformVPIO
        }
        if echoCancellation == .software || noiseSuppression == .software {
            return .softwareAEC3
        }
        if echoCancellation == .disabled && noiseSuppression == .disabled && highpassFilter == .disabled {
            return .bypassed
        }
        return .unknown
    }
}

/// User-selected audio fidelity preferences layered onto channel presets without
/// violating channel policy ceilings.
public struct UserAudioQualityPreferences: Codable, Equatable, Hashable, Sendable {
    #if os(macOS)
    /// macOS desktop defaults to non-ducking mode (in-app WebRTC software AEC3/NS/HPF).
    public static let defaultPreferNonDuckingVoiceMode = true
    #else
    /// iOS / iPadOS strictly preserves Call Mode with Apple platform VPIO.
    public static let defaultPreferNonDuckingVoiceMode = false
    #endif

    public static let `default` = UserAudioQualityPreferences()

    public var targetBitrateBps: Int
    public var hiResAudioEnabled: Bool
    public var voiceProcessingEnabled: Bool
    public var voiceEnhancementTier: VoiceEnhancementTier
    public var preferNonDuckingVoiceMode: Bool

    enum CodingKeys: String, CodingKey {
        case targetBitrateBps
        case hiResAudioEnabled
        case voiceProcessingEnabled
        case voiceEnhancementTier
        case preferNonDuckingVoiceMode
    }

    public init(
        targetBitrateBps: Int = AudioProfilePreset.defaultVoiceBitrateBps,
        hiResAudioEnabled: Bool = false,
        voiceProcessingEnabled: Bool = true,
        voiceEnhancementTier: VoiceEnhancementTier = .standard,
        preferNonDuckingVoiceMode: Bool = UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
    ) {
        self.targetBitrateBps = AudioProfilePreset.clampBitrateBps(targetBitrateBps)
        self.hiResAudioEnabled = hiResAudioEnabled
        self.voiceProcessingEnabled = voiceProcessingEnabled
        self.voiceEnhancementTier = voiceEnhancementTier
        self.preferNonDuckingVoiceMode = preferNonDuckingVoiceMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            targetBitrateBps: try container.decode(Int.self, forKey: .targetBitrateBps),
            hiResAudioEnabled: try container.decode(Bool.self, forKey: .hiResAudioEnabled),
            voiceProcessingEnabled: try container.decode(Bool.self, forKey: .voiceProcessingEnabled),
            voiceEnhancementTier: try container.decodeIfPresent(VoiceEnhancementTier.self, forKey: .voiceEnhancementTier) ?? .standard,
            preferNonDuckingVoiceMode: try container.decodeIfPresent(Bool.self, forKey: .preferNonDuckingVoiceMode)
                ?? Self.defaultPreferNonDuckingVoiceMode
        )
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
    public var inBandFEC: Bool
    public var voiceEnhancementTier: VoiceEnhancementTier
    /// When `true`, forces in-app WebRTC software AEC3/NS/HPF and disallows Apple
    /// platform VPIO to avoid ducking other desktop apps. Defaults `true` on macOS,
    /// `false` on iOS/iPadOS.
    public var preferNonDuckingVoiceMode: Bool

    enum CodingKeys: String, CodingKey {
        case profile
        case noiseCancellationMode
        case echoCancellation
        case noiseSuppression
        case autoGainControl
        case highpassFilter
        case maxBitrateBps
        case stereo
        case dtx
        case red
        case inBandFEC
        case voiceEnhancementTier
        case preferNonDuckingVoiceMode
    }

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
        maxBitrateBps: Int = AudioProfilePreset.defaultVoiceBitrateBps,
        stereo: Bool = false,
        dtx: Bool = true,
        red: Bool = true,
        inBandFEC: Bool = true,
        voiceEnhancementTier: VoiceEnhancementTier? = nil,
        preferNonDuckingVoiceMode: Bool = UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
    ) {
        self.profile = profile
        self.noiseCancellationMode = noiseCancellationMode
        self.echoCancellation = echoCancellation
        self.noiseSuppression = noiseSuppression
        self.autoGainControl = autoGainControl
        self.highpassFilter = highpassFilter
        self.maxBitrateBps = AudioProfilePreset.clampBitrateBps(maxBitrateBps)
        self.stereo = stereo
        self.dtx = dtx
        self.red = red
        self.inBandFEC = inBandFEC
        self.voiceEnhancementTier = voiceEnhancementTier ?? (profile == .musicHiFi ? .off : .standard)
        self.preferNonDuckingVoiceMode = preferNonDuckingVoiceMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProfile = try container.decode(ChannelAudioProfile.self, forKey: .profile)
        self.init(
            profile: decodedProfile,
            noiseCancellationMode: try container.decode(NoiseCancellationMode.self, forKey: .noiseCancellationMode),
            echoCancellation: try container.decode(Bool.self, forKey: .echoCancellation),
            noiseSuppression: try container.decode(Bool.self, forKey: .noiseSuppression),
            autoGainControl: try container.decode(Bool.self, forKey: .autoGainControl),
            highpassFilter: try container.decode(Bool.self, forKey: .highpassFilter),
            maxBitrateBps: try container.decode(Int.self, forKey: .maxBitrateBps),
            stereo: try container.decode(Bool.self, forKey: .stereo),
            dtx: try container.decode(Bool.self, forKey: .dtx),
            red: try container.decode(Bool.self, forKey: .red),
            inBandFEC: try container.decodeIfPresent(Bool.self, forKey: .inBandFEC) ?? true,
            voiceEnhancementTier: try container.decodeIfPresent(VoiceEnhancementTier.self, forKey: .voiceEnhancementTier),
            preferNonDuckingVoiceMode: try container.decodeIfPresent(Bool.self, forKey: .preferNonDuckingVoiceMode)
                ?? UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        )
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
            red: p.red,
            inBandFEC: p.inBandFEC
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
            maxBitrateBps: min(p.maxBitrateBps, p.policyMaxBitrateBps),
            stereo: p.stereo,
            dtx: p.dtx,
            red: p.red,
            inBandFEC: p.inBandFEC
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
            red: red,
            inBandFEC: inBandFEC,
            voiceEnhancementTier: voiceEnhancementTier,
            preferNonDuckingVoiceMode: preferNonDuckingVoiceMode
        )
    }

    /// Applies user target bitrate, Hi-Res Audio mode, and voice processing toggle
    /// onto this base configuration while respecting any lower channel policy ceiling.
    public func applyingUserPreferences(
        _ preferences: UserAudioQualityPreferences,
        policyCeilingBps: Int? = nil
    ) -> AudioProcessingConfig {
        let effectiveCeiling = min(
            profile.policyMaxBitrateBps,
            policyCeilingBps.map(AudioProfilePreset.clampBitrateBps) ?? AudioProfilePreset.maxOpusBitrateBps
        )
        let clampedBitrate = min(AudioProfilePreset.clampBitrateBps(preferences.targetBitrateBps), effectiveCeiling)
        var next = normalized()
        next.maxBitrateBps = clampedBitrate
        next.preferNonDuckingVoiceMode = preferences.preferNonDuckingVoiceMode

        if preferences.hiResAudioEnabled {
            next.stereo = true
            next.dtx = false
            next.red = true
            next.inBandFEC = true
            next.echoCancellation = false
            next.noiseSuppression = false
            next.autoGainControl = false
            next.noiseCancellationMode = .none
            next.voiceEnhancementTier = .off
        } else if profile == .musicHiFi {
            next.voiceEnhancementTier = .off
        } else if !preferences.voiceProcessingEnabled {
            next.echoCancellation = false
            next.noiseSuppression = false
            next.autoGainControl = false
            next.voiceEnhancementTier = .off
            if next.noiseCancellationMode == .webrtcNS {
                next.noiseCancellationMode = .none
            }
        } else {
            next.voiceEnhancementTier = preferences.voiceEnhancementTier
            switch preferences.voiceEnhancementTier {
            case .off:
                next.echoCancellation = false
                next.noiseSuppression = false
                next.noiseCancellationMode = .none
            case .standard:
                break
            case .studioAI, .voiceLockBVC, .voiceIsolationProTSE:
                next.echoCancellation = true
                next.noiseSuppression = false
                next.noiseCancellationMode = .pluginOptional
            }
        }
        return next
    }

    /// Whether switching from `self` to `other` requires updating LiveKit publish options
    /// (`maxBitrateBps`, `dtx`, `red`, `stereo`, or `inBandFEC`).
    public func requiresRepublish(comparedTo other: AudioProcessingConfig) -> Bool {
        maxBitrateBps != other.maxBitrateBps
            || dtx != other.dtx
            || red != other.red
            || stereo != other.stereo
            || inBandFEC != other.inBandFEC
    }

    /// Resolves the effective configuration when connecting with a `JoinTokenResponse`.
    /// When the server supplies an explicit `audioPreset` or `audioProfile`, that channel
    /// preset becomes the baseline; otherwise the caller's existing config is preserved.
    public func resolved(for joinToken: JoinTokenResponse) -> AudioProcessingConfig {
        guard let preset = joinToken.resolvedAudioPreset else { return normalized() }
        let preservedPluginMode: NoiseCancellationMode? =
            (noiseCancellationMode == .pluginOptional) ? .pluginOptional : nil
        var next = AudioProcessingConfig.from(preset: preset, noiseCancellationMode: preservedPluginMode)
        next.preferNonDuckingVoiceMode = preferNonDuckingVoiceMode
        return next
    }

    /// Resolves the effective configuration for a `JoinTokenResponse` and layers optional
    /// user audio quality preferences on top while respecting the channel policy ceiling.
    public func resolved(
        for joinToken: JoinTokenResponse,
        userPreferences: UserAudioQualityPreferences?
    ) -> AudioProcessingConfig {
        let base = resolved(for: joinToken)
        guard let userPreferences else { return base }
        let ceiling = joinToken.resolvedAudioPreset?.policyMaxBitrateBps
            ?? base.profile.policyMaxBitrateBps
        return base.applyingUserPreferences(userPreferences, policyCeilingBps: ceiling)
    }
}

/// Serializes dynamic audio track republishes across rapid preference changes
/// (e.g. `A -> B -> A`) and invalidates `lastPublishedConfig` before disabling
/// the microphone so cancellation, errors, or superseded tasks can never leave
/// an unmuted call silently stuck with the microphone disabled.
@MainActor
public final class AudioRepublishCoordinator {
    public private(set) var lastPublishedConfig: AudioProcessingConfig?
    public private(set) var generation: UInt64 = 0
    private var inFlightTask: Task<Void, Never>?

    public init() {}

    public func markPublished(_ config: AudioProcessingConfig?) {
        lastPublishedConfig = config?.normalized()
    }

    public func reset() {
        generation &+= 1
        inFlightTask?.cancel()
        inFlightTask = nil
        lastPublishedConfig = nil
    }

    public func needsRepublish(for config: AudioProcessingConfig) -> Bool {
        let normalized = config.normalized()
        return lastPublishedConfig?.requiresRepublish(comparedTo: normalized) ?? true
    }

    /// Cancels any previous task, awaits its completion to prevent interleaved
    /// disable/enable calls, and runs `operation` only if it is still the latest
    /// generation.
    @discardableResult
    public func enqueue(
        _ operation: @escaping @MainActor (UInt64) async -> Void
    ) -> Task<Void, Never> {
        generation &+= 1
        let expectedGeneration = generation
        let previous = inFlightTask
        previous?.cancel()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, expectedGeneration == self.generation else { return }
            await operation(expectedGeneration)
        }
        inFlightTask = task
        return task
    }

    public func republishIfNeeded(
        target config: AudioProcessingConfig,
        expectedGeneration: UInt64?,
        canPublish: @MainActor () -> Bool,
        disableMicrophone: @MainActor () async throws -> Void,
        enableMicrophone: @MainActor (AudioProcessingConfig) async throws -> Void
    ) async throws {
        let normalized = config.normalized()
        if let expectedGeneration, expectedGeneration != generation {
            return
        }
        guard canPublish(), needsRepublish(for: normalized) else {
            return
        }
        // Clear lastPublishedConfig BEFORE disabling the microphone so any
        // error, cancellation, or subsequent A -> B -> A switch is guaranteed
        // to see needsRepublish == true and re-enable the microphone.
        lastPublishedConfig = nil
        try await disableMicrophone()
        guard canPublish() else {
            return
        }
        if let expectedGeneration, expectedGeneration != generation {
            return
        }
        try await enableMicrophone(normalized)
        if expectedGeneration == nil || expectedGeneration == generation {
            lastPublishedConfig = normalized
        }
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
