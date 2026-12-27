import Foundation

// MARK: - 5-Tier Voice Enhancement Enum (ADR 0006)

/// Background Voice Cancellation (BVC) tier boundary aligned with ADR 0006.
public enum VoiceEnhancementBVCLevel: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// No background voice cancellation.
    case none
    /// L1 (Zero-Enrollment): Silero VAD v5 + near-field DRR / energy gating.
    case l1
    /// L2a (Speaker-Locked Gate): Local 5–10 s voiceprint enrollment + cosine similarity gate.
    case l2a
    /// L2b (Streaming Separation & Optional Neural AES): Streaming conditional TSE + optional neural AES.
    case l2b
}

/// Five canonical cross-platform voice enhancement tiers defined by ADR 0006.
/// All tiers are OSS self-hosted (`isCloudOnly == false`) and never depend on LiveKit Cloud Krisp.
public enum VoiceEnhancementTier: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    /// Bypass all neural 3A/BVC processing (also forced automatically in `music_hifi` / Hi-Res Audio mode).
    case off = "off"
    /// Lightweight built-in path: linear AEC + built-in WebRTC NS / RNNoise fallback (zero model download).
    case standard = "standard"
    /// On-device 48 kHz neural ANC (DeepFilterNet3) + optional L1 Silero VAD / near-field gate.
    case studioAI = "studio_ai"
    /// L1 + L2a speaker-locked BVC using strictly local voiceprint embedding cosine gating.
    case voiceLockBVC = "voice_lock_bvc"
    /// L1 + L2a + L2b streaming Target Speaker Extraction (TSE) + optional neural residual AES.
    case voiceIsolationProTSE = "voice_isolation_pro_tse"

    public static let `default`: VoiceEnhancementTier = .standard

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Standard"
        case .studioAI: return "Studio AI"
        case .voiceLockBVC: return "Voice Lock BVC"
        case .voiceIsolationProTSE: return "Voice Isolation Pro TSE"
        }
    }

    public var shortDescription: String {
        switch self {
        case .off:
            return "Pass-through without neural suppression. Recommended for Music Hi-Fi and DAW racks."
        case .standard:
            return "Built-in linear AEC with lightweight WebRTC / RNNoise fallback. No downloads required."
        case .studioAI:
            return "48 kHz DeepFilterNet3 neural noise suppression with optional L1 near-field voice gating."
        case .voiceLockBVC:
            return "Locks onto your locally enrolled voiceprint (L2a) to suppress nearby background speakers."
        case .voiceIsolationProTSE:
            return "Streaming Target Speaker Extraction (L2b) for overlapping speakers plus optional neural AES."
        }
    }

    public var bvcLevel: VoiceEnhancementBVCLevel {
        switch self {
        case .off, .standard: return .none
        case .studioAI: return .l1
        case .voiceLockBVC: return .l2a
        case .voiceIsolationProTSE: return .l2b
        }
    }

    /// Always `false`: Mumbo neural 3A and BVC run strictly on-device with OSS self-hosted SFUs.
    public var isCloudOnly: Bool { false }

    /// Whether enabling this tier requires downloading one or more on-demand neural model artifacts.
    public var requiresDownloadedModels: Bool {
        switch self {
        case .off, .standard: return false
        case .studioAI, .voiceLockBVC, .voiceIsolationProTSE: return true
        }
    }

    /// Whether this tier requires a locally enrolled device-only voiceprint.
    public var requiresLocalVoiceprint: Bool {
        switch self {
        case .off, .standard, .studioAI: return false
        case .voiceLockBVC, .voiceIsolationProTSE: return true
        }
    }

    /// Maps this tier to the wire-compatible `NoiseCancellationMode` per ADR 0006 §3.
    public var mappedNoiseCancellationMode: NoiseCancellationMode {
        switch self {
        case .off: return .none
        case .standard: return .webrtcNS
        case .studioAI, .voiceLockBVC, .voiceIsolationProTSE: return .pluginOptional
        }
    }

    /// Built-in WebRTC NS is enabled only for `.standard`; neural tiers disable WebRTC NS to avoid double suppression.
    public var usesWebRTCNoiseSuppression: Bool {
        self == .standard
    }

    /// Linear adaptive AEC (Apple `VoiceProcessingIO`) is active on all non-bypass tiers.
    public var usesLinearAEC: Bool {
        self != .off
    }

    /// Canonical ADR 0006 model IDs required for this tier.
    public var requiredModelIDs: [String] {
        switch self {
        case .off:
            return []
        case .standard:
            return ["rnnoise.builtin.v1"]
        case .studioAI:
            return ["deepfilternet3.standard.48k", "silero.vad.v5"]
        case .voiceLockBVC:
            return ["deepfilternet3.standard.48k", "silero.vad.v5", "bvc.speaker.campplus.v1"]
        case .voiceIsolationProTSE:
            return ["deepfilternet3.standard.48k", "silero.vad.v5", "bvc.speaker.campplus.v1", "bvc.tse.streaming.v1"]
        }
    }
}

// MARK: - Model Manifest & Spec (Aligned with protocol/voice-models.schema.json)

/// Canonical ADR 0006 per-artifact model tier.
public enum VoiceModelTier: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case fallbackBuiltin = "fallback_builtin"
    case standard = "standard"
    case lowLatency = "low_latency"
    case bvcL1 = "bvc_l1"
    case bvcL2a = "bvc_l2a"
    case bvcL2bTSE = "bvc_l2b_tse"
    case neuralAES = "neural_aes"
}

/// Execution runtime for a voice model artifact.
public enum VoiceModelRuntime: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case builtin
    case tract
    case onnxRuntime = "onnx_runtime"
    case rnnoise
}

/// Packaging format verified by SHA-256 prior to extraction or loading.
public enum VoiceModelFormat: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case builtin
    case tarGz = "tar_gz"
    case onnx
    case rawWeights = "raw_weights"
}

/// Model capability flags aligned with `protocol/voice-models.schema.json`.
public struct VoiceModelCapabilities: Codable, Equatable, Hashable, Sendable {
    public let requiresFarEndRef: Bool
    public let requiresVoiceprint: Bool
    public let emitsTargetProb: Bool
    public let supportsStreaming: Bool
    public let requiresResamplingAdapter: Bool
    public let localOnly: Bool
    public let bundledBuiltin: Bool

    enum CodingKeys: String, CodingKey {
        case requiresFarEndRef = "requires_far_end_ref"
        case requiresVoiceprint = "requires_voiceprint"
        case emitsTargetProb = "emits_target_prob"
        case supportsStreaming = "supports_streaming"
        case requiresResamplingAdapter = "requires_resampling_adapter"
        case localOnly = "local_only"
        case bundledBuiltin = "bundled_builtin"
    }

    public init(
        requiresFarEndRef: Bool = false,
        requiresVoiceprint: Bool = false,
        emitsTargetProb: Bool = false,
        supportsStreaming: Bool = true,
        requiresResamplingAdapter: Bool = false,
        localOnly: Bool = true,
        bundledBuiltin: Bool = false
    ) {
        self.requiresFarEndRef = requiresFarEndRef
        self.requiresVoiceprint = requiresVoiceprint
        self.emitsTargetProb = emitsTargetProb
        self.supportsStreaming = supportsStreaming
        self.requiresResamplingAdapter = requiresResamplingAdapter
        self.localOnly = localOnly
        self.bundledBuiltin = bundledBuiltin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requiresFarEndRef = try c.decode(Bool.self, forKey: .requiresFarEndRef)
        requiresVoiceprint = try c.decode(Bool.self, forKey: .requiresVoiceprint)
        emitsTargetProb = try c.decode(Bool.self, forKey: .emitsTargetProb)
        supportsStreaming = try c.decodeIfPresent(Bool.self, forKey: .supportsStreaming) ?? true
        requiresResamplingAdapter = try c.decodeIfPresent(Bool.self, forKey: .requiresResamplingAdapter) ?? false
        localOnly = try c.decodeIfPresent(Bool.self, forKey: .localOnly) ?? true
        bundledBuiltin = try c.decodeIfPresent(Bool.self, forKey: .bundledBuiltin) ?? false
    }
}

/// Validation helpers enforcing ADR 0006 & `protocol/voice-models.schema.json` security invariants.
public enum VoiceModelValidation {
    /// Maximum allowed single-model artifact size (512 MiB).
    public static let maxModelSizeBytes: Int64 = 536_870_912
    /// Required pipeline interface sample rate (48 kHz).
    public static let requiredSampleRateHz: Int = 48_000

    /// Validates a filesystem-safe canonical model ID (`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`, 3...96 chars).
    /// Rejects uppercase letters, whitespace, slashes, backslashes, leading dots, and `..` traversal.
    public static func isValidModelID(_ id: String) -> Bool {
        guard id.count >= 3, id.count <= 96 else { return false }
        guard !id.contains("..") else { return false }
        let scalars = Array(id.unicodeScalars)
        func isAlnumLower(_ s: UnicodeScalar) -> Bool {
            (s.value >= 97 && s.value <= 122) || (s.value >= 48 && s.value <= 57)
        }
        func isSep(_ s: UnicodeScalar) -> Bool {
            s == "." || s == "_" || s == "-"
        }
        guard let first = scalars.first, let last = scalars.last,
              isAlnumLower(first), isAlnumLower(last) else {
            return false
        }
        var previousWasSep = false
        for s in scalars {
            if isAlnumLower(s) {
                previousWasSep = false
            } else if isSep(s) {
                if previousWasSep { return false }
                previousWasSep = true
            } else {
                return false
            }
        }
        return true
    }

    /// Validates an exact 64-character lowercase hexadecimal SHA-256 digest.
    public static func isValidSHA256Hex(_ digest: String) -> Bool {
        guard digest.count == 64 else { return false }
        for s in digest.unicodeScalars {
            let v = s.value
            let isDigit = (v >= 48 && v <= 57)
            let isLowerHex = (v >= 97 && v <= 102)
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }

    /// Validates an HTTPS-only mirror URL with no embedded userinfo (`@` in authority) and no whitespace.
    public static func isValidHTTPSMirrorURL(_ urlString: String) -> Bool {
        guard urlString.count >= 10, urlString.count <= 2048 else { return false }
        guard !urlString.contains(where: { $0.isWhitespace }) else { return false }
        guard let components = URLComponents(string: urlString),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            return false
        }
        // Double-check authority does not contain '@' to block obfuscated userinfo.
        let afterScheme = urlString.dropFirst("https://".count)
        let authority = afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.contains("@") else { return false }
        return true
    }

    /// Sanitizes an optional user-configured mirror base URL string.
    /// Returns `nil` for empty strings; returns normalized string if valid HTTPS; returns `nil` if invalid.
    public static func validatedMirrorBaseURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isValidHTTPSMirrorURL(trimmed) else { return nil }
        return trimmed
    }
}

/// On-demand voice model specification aligned with Issue #428 and `protocol/voice-models.schema.json`.
public struct VoiceModelSpec: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let family: String
    public let tier: VoiceEnhancementTier
    public let modelTier: VoiceModelTier
    public let version: String
    public let runtime: VoiceModelRuntime
    public let format: VoiceModelFormat
    public let license: String
    public let sizeBytes: Int64
    public let checksumAlgorithm: String
    public let sha256: String
    public let downloadURL: URL
    public let fallbackMirrorURLs: [URL]
    public let sampleRateHz: Int
    public let hopSamples: Int
    public let lookaheadSamples: Int
    public let minClientVersion: String
    public let requiresLocalVoiceprint: Bool
    public let capabilities: VoiceModelCapabilities
    public let deprecated: Bool
    public let notes: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case family
        case tier
        case modelTier = "model_tier"
        case version
        case runtime
        case format
        case license
        case sizeBytes = "size_bytes"
        case checksumAlgorithm = "checksum_algorithm"
        case sha256
        case downloadURL = "download_url"
        case fallbackMirrorURLs = "fallback_mirror_urls"
        case mirrorURLs = "mirror_urls"
        case sampleRateHz = "sample_rate_hz"
        case hopSamples = "hop_samples"
        case lookaheadSamples = "lookahead_samples"
        case minClientVersion = "min_client_version"
        case requiresLocalVoiceprint = "requires_local_voiceprint"
        case capabilities
        case deprecated
        case notes
    }

    public init(
        id: String,
        displayName: String,
        family: String = "deepfilternet3",
        tier: VoiceEnhancementTier,
        modelTier: VoiceModelTier? = nil,
        version: String = "1.0.0",
        runtime: VoiceModelRuntime = .onnxRuntime,
        format: VoiceModelFormat = .onnx,
        license: String = "MIT OR Apache-2.0",
        sizeBytes: Int64,
        checksumAlgorithm: String = "sha256",
        sha256: String,
        downloadURL: URL,
        fallbackMirrorURLs: [URL] = [],
        sampleRateHz: Int = VoiceModelValidation.requiredSampleRateHz,
        hopSamples: Int = 480,
        lookaheadSamples: Int = 0,
        minClientVersion: String = "0.2.0",
        requiresLocalVoiceprint: Bool = false,
        capabilities: VoiceModelCapabilities? = nil,
        deprecated: Bool = false,
        notes: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.family = family
        self.tier = tier
        self.modelTier = modelTier ?? Self.defaultModelTier(for: tier)
        self.version = version
        self.runtime = runtime
        self.format = format
        self.license = license
        self.sizeBytes = max(0, sizeBytes)
        self.checksumAlgorithm = checksumAlgorithm
        self.sha256 = sha256
        self.downloadURL = downloadURL
        self.fallbackMirrorURLs = fallbackMirrorURLs
        self.sampleRateHz = sampleRateHz
        self.hopSamples = hopSamples
        self.lookaheadSamples = lookaheadSamples
        self.minClientVersion = minClientVersion
        self.requiresLocalVoiceprint = requiresLocalVoiceprint
        self.capabilities = capabilities ?? VoiceModelCapabilities(
            requiresVoiceprint: requiresLocalVoiceprint,
            bundledBuiltin: runtime == .builtin || format == .builtin
        )
        self.deprecated = deprecated
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? id
        let family = try c.decodeIfPresent(String.self, forKey: .family) ?? "voice"

        // Support both VoiceEnhancementTier and ADR 0006 schema's VoiceModelTier in `"tier"`.
        let resolvedTier: VoiceEnhancementTier
        let resolvedModelTier: VoiceModelTier
        if let enhancementTier = try? c.decode(VoiceEnhancementTier.self, forKey: .tier) {
            resolvedTier = enhancementTier
            resolvedModelTier = try c.decodeIfPresent(VoiceModelTier.self, forKey: .modelTier)
                ?? Self.defaultModelTier(for: enhancementTier)
        } else if let schemaTier = try? c.decode(VoiceModelTier.self, forKey: .tier) {
            resolvedModelTier = schemaTier
            resolvedTier = Self.enhancementTier(for: schemaTier)
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .tier,
                in: c,
                debugDescription: "Unsupported voice model tier."
            )
        }

        let version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        let runtime = try c.decodeIfPresent(VoiceModelRuntime.self, forKey: .runtime) ?? .onnxRuntime
        let format = try c.decodeIfPresent(VoiceModelFormat.self, forKey: .format) ?? .onnx
        let license = try c.decodeIfPresent(String.self, forKey: .license) ?? "MIT OR Apache-2.0"
        let sizeBytes = try c.decode(Int64.self, forKey: .sizeBytes)
        let checksumAlgorithm = try c.decodeIfPresent(String.self, forKey: .checksumAlgorithm) ?? "sha256"
        let sha256 = try c.decode(String.self, forKey: .sha256)

        // Support both `download_url` + `fallback_mirror_urls` and schema `mirror_urls`.
        let downloadURL: URL
        let fallbackMirrorURLs: [URL]
        if let primary = try c.decodeIfPresent(URL.self, forKey: .downloadURL) {
            downloadURL = primary
            fallbackMirrorURLs = try c.decodeIfPresent([URL].self, forKey: .fallbackMirrorURLs) ?? []
        } else if let mirrors = try c.decodeIfPresent([URL].self, forKey: .mirrorURLs), let first = mirrors.first {
            downloadURL = first
            fallbackMirrorURLs = Array(mirrors.dropFirst())
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.downloadURL,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing download_url or mirror_urls.")
            )
        }

        let sampleRateHz = try c.decodeIfPresent(Int.self, forKey: .sampleRateHz) ?? VoiceModelValidation.requiredSampleRateHz
        let hopSamples = try c.decodeIfPresent(Int.self, forKey: .hopSamples) ?? 480
        let lookaheadSamples = try c.decodeIfPresent(Int.self, forKey: .lookaheadSamples) ?? 0
        let minClientVersion = try c.decodeIfPresent(String.self, forKey: .minClientVersion) ?? "0.2.0"
        let capabilities = try c.decodeIfPresent(VoiceModelCapabilities.self, forKey: .capabilities)
        let requiresLocalVoiceprint = try c.decodeIfPresent(Bool.self, forKey: .requiresLocalVoiceprint)
            ?? capabilities?.requiresVoiceprint
            ?? resolvedTier.requiresLocalVoiceprint
        let deprecated = try c.decodeIfPresent(Bool.self, forKey: .deprecated) ?? false
        let notes = try c.decodeIfPresent(String.self, forKey: .notes)

        self.init(
            id: id,
            displayName: displayName,
            family: family,
            tier: resolvedTier,
            modelTier: resolvedModelTier,
            version: version,
            runtime: runtime,
            format: format,
            license: license,
            sizeBytes: sizeBytes,
            checksumAlgorithm: checksumAlgorithm,
            sha256: sha256,
            downloadURL: downloadURL,
            fallbackMirrorURLs: fallbackMirrorURLs,
            sampleRateHz: sampleRateHz,
            hopSamples: hopSamples,
            lookaheadSamples: lookaheadSamples,
            minClientVersion: minClientVersion,
            requiresLocalVoiceprint: requiresLocalVoiceprint,
            capabilities: capabilities,
            deprecated: deprecated,
            notes: notes
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(family, forKey: .family)
        try c.encode(tier, forKey: .tier)
        try c.encode(modelTier, forKey: .modelTier)
        try c.encode(version, forKey: .version)
        try c.encode(runtime, forKey: .runtime)
        try c.encode(format, forKey: .format)
        try c.encode(license, forKey: .license)
        try c.encode(sizeBytes, forKey: .sizeBytes)
        try c.encode(checksumAlgorithm, forKey: .checksumAlgorithm)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(downloadURL, forKey: .downloadURL)
        try c.encode(fallbackMirrorURLs, forKey: .fallbackMirrorURLs)
        try c.encode(sampleRateHz, forKey: .sampleRateHz)
        try c.encode(hopSamples, forKey: .hopSamples)
        try c.encode(lookaheadSamples, forKey: .lookaheadSamples)
        try c.encode(minClientVersion, forKey: .minClientVersion)
        try c.encode(requiresLocalVoiceprint, forKey: .requiresLocalVoiceprint)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(deprecated, forKey: .deprecated)
        try c.encodeIfPresent(notes, forKey: .notes)
    }

    /// True when this artifact is compiled into base installers and requires no download.
    public var isBundledBuiltin: Bool {
        capabilities.bundledBuiltin || format == .builtin || runtime == .builtin
    }

    /// Validates all ADR 0006 manifest invariants for this entry.
    public var isValid: Bool {
        guard VoiceModelValidation.isValidModelID(id),
              checksumAlgorithm == "sha256",
              VoiceModelValidation.isValidSHA256Hex(sha256),
              sizeBytes >= 0,
              sizeBytes <= VoiceModelValidation.maxModelSizeBytes,
              sampleRateHz == VoiceModelValidation.requiredSampleRateHz,
              hopSamples >= 1,
              VoiceModelValidation.isValidHTTPSMirrorURL(downloadURL.absoluteString) else {
            return false
        }
        return fallbackMirrorURLs.allSatisfy { VoiceModelValidation.isValidHTTPSMirrorURL($0.absoluteString) }
    }

    /// Resolves ordered HTTPS download URLs, optionally prepending a user-configured mirror base URL.
    public func resolvedDownloadURLs(customMirrorBaseURL: String? = nil) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()

        func appendIfValid(_ url: URL) {
            let s = url.absoluteString
            guard VoiceModelValidation.isValidHTTPSMirrorURL(s), !seen.contains(s) else { return }
            seen.insert(s)
            result.append(url)
        }

        if let base = VoiceModelValidation.validatedMirrorBaseURL(customMirrorBaseURL) {
            let normalizedBase = base.hasSuffix("/") ? base : base + "/"
            let filename = downloadURL.lastPathComponent.isEmpty ? "\(id).bin" : downloadURL.lastPathComponent
            if let overrideURL = URL(string: normalizedBase + filename) {
                appendIfValid(overrideURL)
            }
        }

        appendIfValid(downloadURL)
        for fallback in fallbackMirrorURLs {
            appendIfValid(fallback)
        }
        return result
    }

    private static func defaultModelTier(for tier: VoiceEnhancementTier) -> VoiceModelTier {
        switch tier {
        case .off, .standard: return .fallbackBuiltin
        case .studioAI: return .standard
        case .voiceLockBVC: return .bvcL2a
        case .voiceIsolationProTSE: return .bvcL2bTSE
        }
    }

    private static func enhancementTier(for modelTier: VoiceModelTier) -> VoiceEnhancementTier {
        switch modelTier {
        case .fallbackBuiltin: return .standard
        case .standard, .lowLatency, .bvcL1: return .studioAI
        case .bvcL2a: return .voiceLockBVC
        case .bvcL2bTSE, .neuralAES: return .voiceIsolationProTSE
        }
    }

    /// Canonical ADR 0006 model catalog using RFC 2606 `example.invalid` placeholder mirrors.
    public static let defaultCatalog: [VoiceModelSpec] = [
        VoiceModelSpec(
            id: "rnnoise.builtin.v1",
            displayName: "RNNoise Built-in Fallback (48 kHz)",
            family: "rnnoise",
            tier: .standard,
            modelTier: .fallbackBuiltin,
            version: "1.0.0",
            runtime: .rnnoise,
            format: .builtin,
            license: "BSD-3-Clause",
            sizeBytes: 87_040,
            sha256: "0000000000000000000000000000000000000000000000000000000000000001",
            downloadURL: URL(string: "https://models.example.invalid/mumbo/voice/v1/rnnoise.builtin.v1")!,
            fallbackMirrorURLs: [],
            hopSamples: 480,
            lookaheadSamples: 0,
            requiresLocalVoiceprint: false,
            capabilities: VoiceModelCapabilities(
                requiresFarEndRef: false,
                requiresVoiceprint: false,
                emitsTargetProb: true,
                supportsStreaming: true,
                requiresResamplingAdapter: false,
                localOnly: true,
                bundledBuiltin: true
            ),
            notes: "Compiled into base installers; zero-download fallback path."
        ),
        VoiceModelSpec(
            id: "deepfilternet3.standard.48k",
            displayName: "DeepFilterNet3 Studio AI (48 kHz)",
            family: "deepfilternet3",
            tier: .studioAI,
            modelTier: .standard,
            version: "3.0.0",
            runtime: .tract,
            format: .tarGz,
            license: "MIT OR Apache-2.0",
            sizeBytes: 8_388_608,
            sha256: "1111111111111111111111111111111111111111111111111111111111111111",
            downloadURL: URL(string: "https://models.example.invalid/mumbo/voice/v1/deepfilternet3.standard.48k.tar.gz")!,
            fallbackMirrorURLs: [
                URL(string: "https://mirror.example.invalid/mumbo/voice/v1/deepfilternet3.standard.48k.tar.gz")!
            ],
            hopSamples: 480,
            lookaheadSamples: 960,
            requiresLocalVoiceprint: false,
            capabilities: VoiceModelCapabilities(
                requiresFarEndRef: false,
                requiresVoiceprint: false,
                emitsTargetProb: false,
                supportsStreaming: true,
                requiresResamplingAdapter: false,
                localOnly: true,
                bundledBuiltin: false
            ),
            notes: "Primary 48 kHz neural noise suppressor (~40 ms algorithmic delay)."
        ),
        VoiceModelSpec(
            id: "silero.vad.v5",
            displayName: "Silero VAD v5 (L1 Near-Field Gate)",
            family: "silero_vad",
            tier: .studioAI,
            modelTier: .bvcL1,
            version: "5.0.0",
            runtime: .onnxRuntime,
            format: .onnx,
            license: "MIT",
            sizeBytes: 2_202_010,
            sha256: "2222222222222222222222222222222222222222222222222222222222222222",
            downloadURL: URL(string: "https://models.example.invalid/mumbo/voice/v1/silero.vad.v5.onnx")!,
            fallbackMirrorURLs: [
                URL(string: "https://mirror.example.invalid/mumbo/voice/v1/silero.vad.v5.onnx")!
            ],
            hopSamples: 480,
            lookaheadSamples: 0,
            requiresLocalVoiceprint: false,
            capabilities: VoiceModelCapabilities(
                requiresFarEndRef: false,
                requiresVoiceprint: false,
                emitsTargetProb: true,
                supportsStreaming: true,
                requiresResamplingAdapter: true,
                localOnly: true,
                bundledBuiltin: false
            ),
            notes: "Zero-enrollment L1 VAD + near-field DRR gating via deterministic 48->16 kHz adapter."
        ),
        VoiceModelSpec(
            id: "bvc.speaker.campplus.v1",
            displayName: "CAM++ Voiceprint Gate (L2a BVC)",
            family: "campplus",
            tier: .voiceLockBVC,
            modelTier: .bvcL2a,
            version: "1.0.0",
            runtime: .onnxRuntime,
            format: .onnx,
            license: "Apache-2.0",
            sizeBytes: 7_340_032,
            sha256: "3333333333333333333333333333333333333333333333333333333333333333",
            downloadURL: URL(string: "https://models.example.invalid/mumbo/voice/v1/bvc.speaker.campplus.v1.onnx")!,
            fallbackMirrorURLs: [
                URL(string: "https://mirror.example.invalid/mumbo/voice/v1/bvc.speaker.campplus.v1.onnx")!
            ],
            hopSamples: 480,
            lookaheadSamples: 0,
            requiresLocalVoiceprint: true,
            capabilities: VoiceModelCapabilities(
                requiresFarEndRef: false,
                requiresVoiceprint: true,
                emitsTargetProb: true,
                supportsStreaming: true,
                requiresResamplingAdapter: true,
                localOnly: true,
                bundledBuiltin: false
            ),
            notes: "Local 5-10 s voiceprint enrollment + cosine similarity gate. Embeddings never leave device."
        ),
        VoiceModelSpec(
            id: "bvc.tse.streaming.v1",
            displayName: "Streaming TSE Separator (L2b Pro)",
            family: "tse",
            tier: .voiceIsolationProTSE,
            modelTier: .bvcL2bTSE,
            version: "1.0.0",
            runtime: .onnxRuntime,
            format: .onnx,
            license: "Apache-2.0",
            sizeBytes: 18_874_368,
            sha256: "4444444444444444444444444444444444444444444444444444444444444444",
            downloadURL: URL(string: "https://models.example.invalid/mumbo/voice/v1/bvc.tse.streaming.v1.onnx")!,
            fallbackMirrorURLs: [
                URL(string: "https://mirror.example.invalid/mumbo/voice/v1/bvc.tse.streaming.v1.onnx")!
            ],
            hopSamples: 480,
            lookaheadSamples: 480,
            requiresLocalVoiceprint: true,
            capabilities: VoiceModelCapabilities(
                requiresFarEndRef: false,
                requiresVoiceprint: true,
                emitsTargetProb: true,
                supportsStreaming: true,
                requiresResamplingAdapter: false,
                localOnly: true,
                bundledBuiltin: false
            ),
            notes: "Streaming conditional Target Speaker Extraction for overlapping talkers."
        )
    ]
}

/// Top-level voice model catalog manifest aligned with `protocol/voice-models.schema.json`.
public struct VoiceModelManifest: Codable, Equatable, Hashable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let defaultMirrorURLs: [URL]
    public let models: [VoiceModelSpec]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case defaultMirrorURLs = "default_mirror_urls"
        case models
    }

    public init(
        schemaVersion: Int = 1,
        generatedAt: String = "2026-12-25T00:00:00Z",
        defaultMirrorURLs: [URL] = [URL(string: "https://models.example.invalid/mumbo/voice/v1/")!],
        models: [VoiceModelSpec] = VoiceModelSpec.defaultCatalog
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.defaultMirrorURLs = defaultMirrorURLs
        self.models = models
    }

    public static let `default` = VoiceModelManifest()

    public func model(withID id: String) -> VoiceModelSpec? {
        models.first { $0.id == id }
    }

    public func modelsRequired(for tier: VoiceEnhancementTier) -> [VoiceModelSpec] {
        let required = Set(tier.requiredModelIDs)
        return models.filter { required.contains($0.id) }
    }

    /// Validates schema version, mirror URLs, unique model IDs, and every model entry.
    public var isValid: Bool {
        guard schemaVersion == 1,
              !defaultMirrorURLs.isEmpty,
              !models.isEmpty,
              defaultMirrorURLs.allSatisfy({ VoiceModelValidation.isValidHTTPSMirrorURL($0.absoluteString) }) else {
            return false
        }
        let ids = Set(models.map(\.id))
        guard ids.count == models.count else { return false }
        return models.allSatisfy(\.isValid)
    }
}

// MARK: - Runtime State, Hi-Res Bypass & RTF > 0.5 Hysteresis Watchdog

/// Reason why the active runtime enhancement tier differs from the user's configured tier.
public enum VoiceEnhancementFallbackReason: String, Codable, Equatable, Hashable, Sendable {
    case none
    case hiResOrMusicBypass = "hi_res_or_music_bypass"
    case rtfBudgetExceeded = "rtf_budget_exceeded"
    case modelUnavailable = "model_unavailable"
    case voiceprintMissing = "voiceprint_missing"
    case processingError = "processing_error"
    case residualEchoFallback = "residual_echo_fallback"
}

/// Telemetry snapshot for non-ducking software AEC monitoring and residual echo-suppression fallback.
///
/// Signal-placement caveat: telemetry captured inside `capturePostProcessingDelegate` reflects
/// post-APM residual echo behavior (or offline synthetic simulations) rather than raw
/// un-cancelled acoustic microphone input. `hardwareDeviceVerified` MUST stay `false` until a
/// physical macOS loudspeaker acoustic rig verifies end-to-end ERLE >= 15.0 dB.
public struct VoiceEnhancementAECTelemetry: Codable, Equatable, Hashable, Sendable {
    public static let syntheticOrPostAPMContext = "synthetic_or_post_apm"
    public static let hardwareVerifiedContext = "hardware_verified"

    public let erleDB: Double
    public let doubleTalkClipRatio: Double
    public let howlingDetected: Bool
    public let residualFallbackActive: Bool
    public let farEndReferenceActive: Bool
    public let hardwareDeviceVerified: Bool
    public let measurementContext: String

    public static let idle = VoiceEnhancementAECTelemetry()

    public init(
        erleDB: Double = 0.0,
        doubleTalkClipRatio: Double = 0.0,
        howlingDetected: Bool = false,
        residualFallbackActive: Bool = false,
        farEndReferenceActive: Bool = false,
        hardwareDeviceVerified: Bool = false,
        measurementContext: String? = nil
    ) {
        self.erleDB = erleDB.isFinite ? max(-24.0, min(60.0, erleDB)) : 0.0
        self.doubleTalkClipRatio = doubleTalkClipRatio.isFinite ? max(0.0, min(1.0, doubleTalkClipRatio)) : 0.0
        self.howlingDetected = howlingDetected
        self.residualFallbackActive = residualFallbackActive
        self.farEndReferenceActive = farEndReferenceActive
        self.hardwareDeviceVerified = hardwareDeviceVerified
        self.measurementContext = measurementContext ?? (
            hardwareDeviceVerified ? Self.hardwareVerifiedContext : Self.syntheticOrPostAPMContext
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let erle = try c.decodeIfPresent(Double.self, forKey: .erleDB) ?? 0.0
        let clipRatio = try c.decodeIfPresent(Double.self, forKey: .doubleTalkClipRatio) ?? 0.0
        let howling = try c.decodeIfPresent(Bool.self, forKey: .howlingDetected) ?? false
        let residualActive = try c.decodeIfPresent(Bool.self, forKey: .residualFallbackActive) ?? false
        let farEndActive = try c.decodeIfPresent(Bool.self, forKey: .farEndReferenceActive) ?? false
        let hwVerified = try c.decodeIfPresent(Bool.self, forKey: .hardwareDeviceVerified) ?? false
        let context = try c.decodeIfPresent(String.self, forKey: .measurementContext)
        self.init(
            erleDB: erle,
            doubleTalkClipRatio: clipRatio,
            howlingDetected: howling,
            residualFallbackActive: residualActive,
            farEndReferenceActive: farEndActive,
            hardwareDeviceVerified: hwVerified,
            measurementContext: context
        )
    }

    /// True when the telemetry originates from offline synthetic tests or post-APM monitoring
    /// rather than a verified physical loudspeaker acoustic rig.
    public var isSyntheticOrPostAPM: Bool {
        !hardwareDeviceVerified
    }
}

/// Snapshot of the live voice enhancement pipeline state reported to UI and diagnostics.
public struct VoiceEnhancementRuntimeState: Codable, Equatable, Hashable, Sendable {
    public let configuredTier: VoiceEnhancementTier
    public let activeTier: VoiceEnhancementTier
    public let fallbackReason: VoiceEnhancementFallbackReason
    public let rtfEstimate: Double
    public let isBypassedForHiRes: Bool
    public let activeFallbackTier: VoiceEnhancementTier?
    public let statusMessage: String?
    public let aecTelemetry: VoiceEnhancementAECTelemetry?

    public init(
        configuredTier: VoiceEnhancementTier = .standard,
        activeTier: VoiceEnhancementTier = .standard,
        fallbackReason: VoiceEnhancementFallbackReason = .none,
        rtfEstimate: Double = 0.0,
        isBypassedForHiRes: Bool = false,
        activeFallbackTier: VoiceEnhancementTier? = nil,
        statusMessage: String? = nil,
        aecTelemetry: VoiceEnhancementAECTelemetry? = nil
    ) {
        self.configuredTier = configuredTier
        self.activeTier = activeTier
        self.fallbackReason = fallbackReason
        self.rtfEstimate = rtfEstimate.isFinite ? max(0.0, rtfEstimate) : 0.0
        self.isBypassedForHiRes = isBypassedForHiRes
        self.activeFallbackTier = activeFallbackTier
        self.statusMessage = statusMessage
        self.aecTelemetry = aecTelemetry
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let configuredTier = try c.decodeIfPresent(VoiceEnhancementTier.self, forKey: .configuredTier) ?? .standard
        let activeTier = try c.decodeIfPresent(VoiceEnhancementTier.self, forKey: .activeTier) ?? .standard
        let fallbackReason = try c.decodeIfPresent(VoiceEnhancementFallbackReason.self, forKey: .fallbackReason) ?? .none
        let rtfEstimate = try c.decodeIfPresent(Double.self, forKey: .rtfEstimate) ?? 0.0
        let isBypassedForHiRes = try c.decodeIfPresent(Bool.self, forKey: .isBypassedForHiRes) ?? false
        let activeFallbackTier = try c.decodeIfPresent(VoiceEnhancementTier.self, forKey: .activeFallbackTier)
        let statusMessage = try c.decodeIfPresent(String.self, forKey: .statusMessage)
        let aecTelemetry = try c.decodeIfPresent(VoiceEnhancementAECTelemetry.self, forKey: .aecTelemetry)
        self.init(
            configuredTier: configuredTier,
            activeTier: activeTier,
            fallbackReason: fallbackReason,
            rtfEstimate: rtfEstimate,
            isBypassedForHiRes: isBypassedForHiRes,
            activeFallbackTier: activeFallbackTier,
            statusMessage: statusMessage,
            aecTelemetry: aecTelemetry
        )
    }

    public var isDegraded: Bool {
        fallbackReason == .rtfBudgetExceeded || fallbackReason == .processingError
    }

    public static let idle = VoiceEnhancementRuntimeState()
}

/// Pure policy helpers for Hi-Res / `music_hifi` auto-bypass and tier resolution.
public enum VoiceEnhancementPolicy {
    /// Returns `true` when neural 3A, BVC, and Post-VAD AGC MUST be automatically bypassed.
    public static func shouldBypassForHiRes(
        profile: ChannelAudioProfile,
        hiResAudioEnabled: Bool
    ) -> Bool {
        profile == .musicHiFi || hiResAudioEnabled
    }

    /// Resolves the effective runtime state for a configured tier given channel profile,
    /// Hi-Res toggle, model readiness, and local voiceprint availability.
    public static func resolveRuntimeState(
        configuredTier: VoiceEnhancementTier,
        profile: ChannelAudioProfile,
        hiResAudioEnabled: Bool,
        voiceProcessingEnabled: Bool = true,
        hasRequiredModels: Bool = true,
        hasLocalVoiceprint: Bool = true,
        rtfEstimate: Double = 0.0
    ) -> VoiceEnhancementRuntimeState {
        if shouldBypassForHiRes(profile: profile, hiResAudioEnabled: hiResAudioEnabled) {
            return VoiceEnhancementRuntimeState(
                configuredTier: configuredTier,
                activeTier: .off,
                fallbackReason: .hiResOrMusicBypass,
                rtfEstimate: 0.0,
                isBypassedForHiRes: true,
                activeFallbackTier: .off,
                statusMessage: "Automatically bypassed in Music Hi-Fi / Hi-Res Audio mode."
            )
        }

        if !voiceProcessingEnabled || configuredTier == .off {
            return VoiceEnhancementRuntimeState(
                configuredTier: configuredTier,
                activeTier: .off,
                fallbackReason: .none,
                rtfEstimate: 0.0,
                isBypassedForHiRes: false,
                activeFallbackTier: nil,
                statusMessage: nil
            )
        }

        if configuredTier.requiresDownloadedModels && !hasRequiredModels {
            return VoiceEnhancementRuntimeState(
                configuredTier: configuredTier,
                activeTier: .standard,
                fallbackReason: .modelUnavailable,
                rtfEstimate: rtfEstimate,
                isBypassedForHiRes: false,
                activeFallbackTier: .standard,
                statusMessage: "Required neural models are not downloaded yet; using Standard fallback."
            )
        }

        if configuredTier.requiresLocalVoiceprint && !hasLocalVoiceprint {
            return VoiceEnhancementRuntimeState(
                configuredTier: configuredTier,
                activeTier: hasRequiredModels ? .studioAI : .standard,
                fallbackReason: .voiceprintMissing,
                rtfEstimate: rtfEstimate,
                isBypassedForHiRes: false,
                activeFallbackTier: hasRequiredModels ? .studioAI : .standard,
                statusMessage: "Enroll a local voiceprint to enable \(configuredTier.displayName)."
            )
        }

        return VoiceEnhancementRuntimeState(
            configuredTier: configuredTier,
            activeTier: configuredTier,
            fallbackReason: .none,
            rtfEstimate: rtfEstimate,
            isBypassedForHiRes: false,
            activeFallbackTier: nil,
            statusMessage: nil
        )
    }
}

/// Transition emitted by `VoiceEnhancementRTFWatchdog`.
public enum VoiceEnhancementRTFTransition: Equatable, Sendable {
    case unchanged
    case degraded(from: VoiceEnhancementTier, to: VoiceEnhancementTier, rtf: Double)
    case recoveredReady(rtf: Double)
}

/// Real-Time Factor (`RTF = processDuration / frameBudget`) hysteresis watchdog.
/// When a neural tier sustains `RTF > 0.5` across `overBudgetHopsToDegrade` consecutive hops,
/// it steps down automatically to `.standard` (WebRTC/RNNoise fallback) and stays degraded
/// until the user retries or sustained low RTF allows recovery.
public struct VoiceEnhancementRTFWatchdog: Equatable, Sendable {
    public static let defaultRTFThreshold: Double = 0.5
    public static let defaultRecoveryRTFThreshold: Double = 0.35
    public static let defaultOverBudgetHopsToDegrade: Int = 5
    public static let defaultUnderBudgetHopsToRecover: Int = 20

    public let rtfThreshold: Double
    public let recoveryRTFThreshold: Double
    public let overBudgetHopsToDegrade: Int
    public let underBudgetHopsToRecover: Int

    public private(set) var ewmaRTF: Double = 0.0
    public private(set) var consecutiveOverBudgetHops: Int = 0
    public private(set) var consecutiveRecoveryHops: Int = 0
    public private(set) var isDegraded: Bool = false
    public private(set) var degradedFromTier: VoiceEnhancementTier?

    public init(
        rtfThreshold: Double = defaultRTFThreshold,
        recoveryRTFThreshold: Double = defaultRecoveryRTFThreshold,
        overBudgetHopsToDegrade: Int = defaultOverBudgetHopsToDegrade,
        underBudgetHopsToRecover: Int = defaultUnderBudgetHopsToRecover
    ) {
        self.rtfThreshold = max(0.1, min(1.0, rtfThreshold.isFinite ? rtfThreshold : Self.defaultRTFThreshold))
        self.recoveryRTFThreshold = max(0.05, min(self.rtfThreshold, recoveryRTFThreshold.isFinite ? recoveryRTFThreshold : Self.defaultRecoveryRTFThreshold))
        self.overBudgetHopsToDegrade = max(1, overBudgetHopsToDegrade)
        self.underBudgetHopsToRecover = max(1, underBudgetHopsToRecover)
    }

    public mutating func reset() {
        ewmaRTF = 0.0
        consecutiveOverBudgetHops = 0
        consecutiveRecoveryHops = 0
        isDegraded = false
        degradedFromTier = nil
    }

    /// Records one processing hop and evaluates hysteresis step-down / recovery readiness.
    @discardableResult
    public mutating func recordHop(
        processDurationSeconds: Double,
        frameBudgetSeconds: Double,
        currentTier: VoiceEnhancementTier
    ) -> VoiceEnhancementRTFTransition {
        guard processDurationSeconds.isFinite,
              frameBudgetSeconds.isFinite,
              processDurationSeconds >= 0.0,
              frameBudgetSeconds > 0.0 else {
            return .unchanged
        }

        let instantRTF = processDurationSeconds / frameBudgetSeconds
        ewmaRTF = ewmaRTF == 0.0 ? instantRTF : (0.75 * ewmaRTF + 0.25 * instantRTF)

        guard currentTier != .off, currentTier != .standard else {
            consecutiveOverBudgetHops = 0
            return .unchanged
        }

        if !isDegraded {
            if instantRTF > rtfThreshold {
                consecutiveOverBudgetHops += 1
                if consecutiveOverBudgetHops >= overBudgetHopsToDegrade {
                    isDegraded = true
                    degradedFromTier = currentTier
                    consecutiveRecoveryHops = 0
                    return .degraded(from: currentTier, to: .standard, rtf: ewmaRTF)
                }
            } else {
                consecutiveOverBudgetHops = 0
            }
            return .unchanged
        } else {
            if instantRTF <= recoveryRTFThreshold {
                consecutiveRecoveryHops += 1
                if consecutiveRecoveryHops >= underBudgetHopsToRecover {
                    return .recoveredReady(rtf: ewmaRTF)
                }
            } else {
                consecutiveRecoveryHops = 0
            }
            return .unchanged
        }
    }
}
