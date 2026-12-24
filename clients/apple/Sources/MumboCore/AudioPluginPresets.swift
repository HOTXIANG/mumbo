import Foundation

// MARK: - Audio Plugin Rack Core Models (Zero LiveKit imports)

public enum MumboPluginSource: String, Codable, Equatable, Hashable, Sendable {
    case audioUnit
}

public enum MumboAudioRackConfig {
    public static let defaultInsertSlots = 8
    public static let maxInsertSlots = 100
    public static let minStageGain: Float = 0.0
    public static let maxStageGain: Float = 4.0
    public static let minMix: Float = 0.0
    public static let maxMix: Float = 1.0
    public static let minSendGain: Float = 0.0
    public static let maxSendGain: Float = 2.0

    public static func clampSlotCount(_ count: Int) -> Int {
        max(1, min(maxInsertSlots, count))
    }

    public static func sanitizeGain(_ gain: Float) -> Float {
        guard gain.isFinite else { return 1.0 }
        return max(minStageGain, min(maxStageGain, gain))
    }

    public static func sanitizeMix(_ mix: Float) -> Float {
        guard mix.isFinite else { return 1.0 }
        return max(minMix, min(maxMix, mix))
    }

    public static func sanitizeSendGain(_ gain: Float) -> Float {
        guard gain.isFinite else { return 1.0 }
        return max(minSendGain, min(maxSendGain, gain))
    }
}

public enum MumboTrackKey: Equatable, Hashable, Sendable {
    case input
    case sidetone
    case masterBus1
    case masterBus2
    case remoteUser(identity: String)

    /// Backwards-compatible alias pointing to the migrated primary master bus (`masterBus1`).
    public static let masterBus: MumboTrackKey = .masterBus1

    /// All 4 fixed DAW rack tracks in mixer display order.
    public static let fixedTracks: [MumboTrackKey] = [
        .input,
        .sidetone,
        .masterBus1,
        .masterBus2
    ]

    public var rawKey: String {
        switch self {
        case .input: return "input"
        case .sidetone: return "sidetone"
        case .masterBus1: return "masterBus1"
        case .masterBus2: return "masterBus2"
        case let .remoteUser(identity): return "remote:\(identity)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .input: return "IN"
        case .sidetone: return "MON"
        case .masterBus1: return "M1"
        case .masterBus2: return "M2"
        case .remoteUser: return "USR"
        }
    }

    public var displayTitle: String {
        switch self {
        case .input: return "Input Track"
        case .sidetone: return "Sidetone Track"
        case .masterBus1: return "Master Bus 1"
        case .masterBus2: return "Master Bus 2"
        case let .remoteUser(identity): return "User: \(identity)"
        }
    }

    public var displaySubtitle: String {
        switch self {
        case .input: return "Local microphone before encode"
        case .sidetone: return "Dedicated local monitor bus after input"
        case .masterBus1: return "Post-mix output bus 1"
        case .masterBus2: return "Post-mix output bus 2"
        case .remoteUser: return "Remote participant"
        }
    }

    public var isMasterBus: Bool {
        switch self {
        case .masterBus1, .masterBus2: return true
        case .input, .sidetone, .remoteUser: return false
        }
    }

    /// `sidetone`, `masterBus1`, and `masterBus2` are terminal buses and cannot emit sends.
    public var canEmitSend: Bool {
        switch self {
        case .input, .remoteUser: return true
        case .sidetone, .masterBus1, .masterBus2: return false
        }
    }

    /// Maps legacy persisted track keys (e.g. `"masterBus"`) to their canonical v2 key (`"masterBus1"`).
    public static func migrateRawKey(_ rawKey: String) -> String {
        if rawKey == "masterBus" {
            return MumboTrackKey.masterBus1.rawKey
        }
        return rawKey
    }

    public init?(rawKey: String) {
        let canonical = Self.migrateRawKey(rawKey)
        if canonical == "input" {
            self = .input
        } else if canonical == "sidetone" {
            self = .sidetone
        } else if canonical == "masterBus1" {
            self = .masterBus1
        } else if canonical == "masterBus2" {
            self = .masterBus2
        } else if canonical.hasPrefix("remote:") {
            let identity = String(canonical.dropFirst("remote:".count))
            guard !identity.isEmpty else { return nil }
            self = .remoteUser(identity: identity)
        } else {
            return nil
        }
    }
}

// MARK: - Track Sends & DFS Cycle Prevention

public enum TrackSendMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case audio
    case sidechain
}

public struct TrackSendRoute: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var sourceKey: String
    public var destinationKey: String
    public var mode: TrackSendMode
    public var gain: Float

    public var id: String { "\(sourceKey)->\(destinationKey):\(mode.rawValue)" }

    enum CodingKeys: String, CodingKey {
        case sourceKey, destinationKey, mode, gain
    }

    public init(
        sourceKey: String,
        destinationKey: String,
        mode: TrackSendMode = .audio,
        gain: Float = 1.0
    ) {
        self.sourceKey = MumboTrackKey.migrateRawKey(sourceKey)
        self.destinationKey = MumboTrackKey.migrateRawKey(destinationKey)
        self.mode = mode
        self.gain = MumboAudioRackConfig.sanitizeSendGain(gain)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawSource = try container.decode(String.self, forKey: .sourceKey)
        let rawDestination = try container.decode(String.self, forKey: .destinationKey)
        sourceKey = MumboTrackKey.migrateRawKey(rawSource)
        destinationKey = MumboTrackKey.migrateRawKey(rawDestination)
        mode = try container.decodeIfPresent(TrackSendMode.self, forKey: .mode) ?? .audio
        let rawGain = try container.decodeIfPresent(Float.self, forKey: .gain) ?? 1.0
        gain = MumboAudioRackConfig.sanitizeSendGain(rawGain)
    }
}

public enum MumboTrackSendRouter {
    public enum SendValidationError: Error, Equatable, Sendable {
        case invalidSourceTrack(String)
        case invalidDestinationTrack(String)
        case sourceCannotSend(String)
        case selfSendNotAllowed(String)
        case invalidSidetoneSource(String)
        case invalidSidetoneMode
        case wouldCreateCycle(source: String, destination: String)

        public var message: String {
            switch self {
            case let .invalidSourceTrack(key):
                return "Unknown source track: \(key)."
            case let .invalidDestinationTrack(key):
                return "Unknown destination track: \(key)."
            case let .sourceCannotSend(key):
                return "\(MumboTrackKey(rawKey: key)?.displayTitle ?? key) cannot emit sends."
            case let .selfSendNotAllowed(key):
                return "Cannot route \(MumboTrackKey(rawKey: key)?.displayTitle ?? key) to itself."
            case .invalidSidetoneSource:
                return "Sidetone Track only accepts sends from Input Track."
            case .invalidSidetoneMode:
                return "Sidetone Track only accepts audio sends (sidechain is not supported)."
            case let .wouldCreateCycle(source, destination):
                return "Send route \(source) → \(destination) would create a feedback cycle."
            }
        }
    }

    /// DFS reachability check: returns `true` if adding `source -> destination` creates a self-loop or directed cycle.
    public static func wouldCreateSendCycle(
        from source: String,
        to destination: String,
        existingRoutes: [TrackSendRoute]
    ) -> Bool {
        let canonicalSource = MumboTrackKey.migrateRawKey(source)
        let canonicalDestination = MumboTrackKey.migrateRawKey(destination)
        if canonicalSource == canonicalDestination {
            return true
        }

        var adjacency: [String: [String]] = [:]
        for route in existingRoutes {
            let src = MumboTrackKey.migrateRawKey(route.sourceKey)
            let dst = MumboTrackKey.migrateRawKey(route.destinationKey)
            adjacency[src, default: []].append(dst)
        }

        var visited = Set<String>()
        var stack = [canonicalDestination]
        while let current = stack.popLast() {
            if current == canonicalSource {
                return true
            }
            if !visited.insert(current).inserted {
                continue
            }
            if let neighbors = adjacency[current] {
                stack.append(contentsOf: neighbors)
            }
        }
        return false
    }

    /// Validates a candidate `TrackSendRoute` against all structural and cycle constraints.
    public static func validateRoute(
        _ candidate: TrackSendRoute,
        existingRoutes: [TrackSendRoute]
    ) -> Result<TrackSendRoute, SendValidationError> {
        let normalized = TrackSendRoute(
            sourceKey: candidate.sourceKey,
            destinationKey: candidate.destinationKey,
            mode: candidate.mode,
            gain: candidate.gain
        )

        guard let sourceTrack = MumboTrackKey(rawKey: normalized.sourceKey) else {
            return .failure(.invalidSourceTrack(normalized.sourceKey))
        }
        guard let destinationTrack = MumboTrackKey(rawKey: normalized.destinationKey) else {
            return .failure(.invalidDestinationTrack(normalized.destinationKey))
        }
        guard sourceTrack.canEmitSend else {
            return .failure(.sourceCannotSend(normalized.sourceKey))
        }
        guard normalized.sourceKey != normalized.destinationKey else {
            return .failure(.selfSendNotAllowed(normalized.sourceKey))
        }
        if destinationTrack == .sidetone {
            guard sourceTrack == .input else {
                return .failure(.invalidSidetoneSource(normalized.sourceKey))
            }
            guard normalized.mode == .audio else {
                return .failure(.invalidSidetoneMode)
            }
        }

        let others = existingRoutes.filter { $0.id != normalized.id }
        if wouldCreateSendCycle(from: normalized.sourceKey, to: normalized.destinationKey, existingRoutes: others) {
            return .failure(.wouldCreateCycle(source: normalized.sourceKey, destination: normalized.destinationKey))
        }

        return .success(normalized)
    }

    public static func canAddRoute(
        source: String,
        destination: String,
        mode: TrackSendMode,
        existingRoutes: [TrackSendRoute]
    ) -> Bool {
        if case .success = validateRoute(
            TrackSendRoute(sourceKey: source, destinationKey: destination, mode: mode),
            existingRoutes: existingRoutes
        ) {
            return true
        }
        return false
    }

    /// Returns audible upstream sends that may be mixed into `destinationKey` during rendering.
    ///
    /// **Anti-comb-filter invariant:** Master Buses (`masterBus1`, `masterBus2`) already receive
    /// the post-mix render output from LiveKit and MUST NEVER mix upstream audio sends again.
    public static func effectiveMixableAudioSends(
        for destinationKey: String,
        routes: [TrackSendRoute]
    ) -> [TrackSendRoute] {
        let canonicalDestination = MumboTrackKey.migrateRawKey(destinationKey)
        guard let destTrack = MumboTrackKey(rawKey: canonicalDestination) else { return [] }
        if destTrack.isMasterBus {
            return []
        }

        var result: [TrackSendRoute] = []
        var seenSources = Set<String>()
        for route in routes {
            let src = MumboTrackKey.migrateRawKey(route.sourceKey)
            let dst = MumboTrackKey.migrateRawKey(route.destinationKey)
            guard dst == canonicalDestination, route.mode == .audio, src != dst else { continue }
            guard let sourceTrack = MumboTrackKey(rawKey: src), sourceTrack.canEmitSend else { continue }
            if destTrack == .sidetone && sourceTrack != .input { continue }
            if seenSources.insert(src).inserted {
                result.append(TrackSendRoute(sourceKey: src, destinationKey: dst, mode: .audio, gain: route.gain))
            }
        }
        return result
    }

    /// Returns sidechain sends targeting `destinationKey` (never mixes audio into the main output path).
    public static func effectiveSidechainSends(
        for destinationKey: String,
        routes: [TrackSendRoute]
    ) -> [TrackSendRoute] {
        let canonicalDestination = MumboTrackKey.migrateRawKey(destinationKey)
        guard let destTrack = MumboTrackKey(rawKey: canonicalDestination), destTrack != .sidetone else {
            return []
        }
        var result: [TrackSendRoute] = []
        var seenSources = Set<String>()
        for route in routes {
            let src = MumboTrackKey.migrateRawKey(route.sourceKey)
            let dst = MumboTrackKey.migrateRawKey(route.destinationKey)
            guard dst == canonicalDestination, route.mode == .sidechain, src != dst else { continue }
            guard let sourceTrack = MumboTrackKey(rawKey: src), sourceTrack.canEmitSend else { continue }
            if seenSources.insert(src).inserted {
                result.append(TrackSendRoute(sourceKey: src, destinationKey: dst, mode: .sidechain, gain: route.gain))
            }
        }
        return result
    }

    /// Migrates legacy keys and drops any invalid, duplicate, or cycle-forming routes safely.
    public static func sanitizedRoutes(_ routes: [TrackSendRoute]) -> [TrackSendRoute] {
        var accepted: [TrackSendRoute] = []
        var seenIDs = Set<String>()
        for route in routes {
            if case let .success(valid) = validateRoute(route, existingRoutes: accepted),
               seenIDs.insert(valid.id).inserted {
                accepted.append(valid)
            }
        }
        return accepted
    }

    /// Evaluates whether a sidechain route's source track is currently available in the active audio pipeline.
    /// Remote user sources are preserved (never silently deleted) and reported with a placeholder reason
    /// when running in post-mix Option B mode or when the remote participant is absent.
    public static func sidechainSourceStatus(
        for route: TrackSendRoute,
        availableRemoteIdentities: Set<String> = [],
        supportsRemotePreMix: Bool = false
    ) -> MumboSidechainSourceStatus {
        let canonicalSource = MumboTrackKey.migrateRawKey(route.sourceKey)
        guard let track = MumboTrackKey(rawKey: canonicalSource) else {
            return MumboSidechainSourceStatus(
                route: route,
                isAvailable: false,
                displayName: canonicalSource,
                placeholderReason: "Unavailable sidechain source"
            )
        }

        switch track {
        case .input:
            return MumboSidechainSourceStatus(
                route: route,
                isAvailable: true,
                displayName: track.displayTitle,
                placeholderReason: nil
            )
        case let .remoteUser(identity):
            if !supportsRemotePreMix {
                return MumboSidechainSourceStatus(
                    route: route,
                    isAvailable: false,
                    displayName: track.displayTitle,
                    placeholderReason: "Per-user sidechain is inactive in post-mix mode"
                )
            }
            if !availableRemoteIdentities.contains(identity) {
                return MumboSidechainSourceStatus(
                    route: route,
                    isAvailable: false,
                    displayName: track.displayTitle,
                    placeholderReason: "Participant \"\(identity)\" is currently offline"
                )
            }
            return MumboSidechainSourceStatus(
                route: route,
                isAvailable: true,
                displayName: track.displayTitle,
                placeholderReason: nil
            )
        case .sidetone, .masterBus1, .masterBus2:
            return MumboSidechainSourceStatus(
                route: route,
                isAvailable: false,
                displayName: track.displayTitle,
                placeholderReason: "\(track.displayTitle) cannot act as a sidechain source"
            )
        }
    }
}

/// UI/diagnostic status describing whether a configured sidechain source is live or showing a placeholder.
public struct MumboSidechainSourceStatus: Identifiable, Equatable, Sendable {
    public let route: TrackSendRoute
    public let isAvailable: Bool
    public let displayName: String
    public let placeholderReason: String?

    public var id: String { route.id }

    public init(
        route: TrackSendRoute,
        isAvailable: Bool,
        displayName: String,
        placeholderReason: String?
    ) {
        self.route = route
        self.isAvailable = isAvailable
        self.displayName = displayName
        self.placeholderReason = placeholderReason
    }
}

// MARK: - Plugin Categories & Custom Overrides

/// Built-in DAW effect categories used for automatic plugin grouping and picker filtering.
public enum MumboPluginCategory: String, Codable, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case dynamics
    case eq
    case reverb
    case delay
    case modulation
    case distortion
    case utility
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dynamics: return "Dynamics"
        case .eq: return "EQ & Filter"
        case .reverb: return "Reverb"
        case .delay: return "Delay"
        case .modulation: return "Modulation"
        case .distortion: return "Distortion & Saturation"
        case .utility: return "Utility"
        case .other: return "Other"
        }
    }

    public var systemImage: String {
        switch self {
        case .dynamics: return "waveform.badge.minus"
        case .eq: return "slider.vertical.3"
        case .reverb: return "aqi.medium"
        case .delay: return "repeat"
        case .modulation: return "waveform.path.ecg"
        case .distortion: return "bolt.fill"
        case .utility: return "wrench.and.screwdriver"
        case .other: return "puzzlepiece.extension"
        }
    }
}

/// Stores automatic category heuristics plus user-defined category overrides keyed by canonical AU identity.
/// Kept separate from `MumboTrackChainPresetFile` so the cross-platform Preset v2 schema stays unchanged.
public struct MumboPluginCategoryStore: Codable, Equatable, Sendable {
    public private(set) var overridesByIdentifier: [String: String]

    public init(overridesByIdentifier: [String: String] = [:]) {
        var normalized: [String: String] = [:]
        for (rawID, rawCategory) in overridesByIdentifier {
            let trimmed = rawCategory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = MumboAudioPluginChainPreset.componentIdentity(rawID, source: .audioUnit)
            normalized[key] = trimmed
        }
        self.overridesByIdentifier = normalized
    }

    public static func autoCategory(
        name: String,
        subtitle: String = "",
        typeLabel: String = ""
    ) -> MumboPluginCategory {
        let haystack = "\(name) \(subtitle) \(typeLabel)".lowercased()
        let rules: [(MumboPluginCategory, [String])] = [
            (.dynamics, ["compressor", "comp", "limiter", "limit", "dynamics", "gate", "expander", "ducker", "de-ess", "deess", "transient", "maximizer", "leveller", "leveler", "agc"]),
            (.eq, ["eq", "equalizer", "filter", "highpass", "high pass", "lowpass", "low pass", "bandpass", "band pass", "notch", "shelf", "tilt", "parametric", "graphic eq"]),
            (.reverb, ["reverb", "verb", "hall", "plate", "spring", "chamber", "convolution", "ambience", "matrixreverb", "rogerbeep"]),
            (.delay, ["delay", "echo", "slapback", "pingpong", "ping-pong", "tape delay"]),
            (.modulation, ["chorus", "flanger", "phaser", "tremolo", "vibrato", "rotary", "pitch", "harmonizer", "autotune", "modulator", "shifter"]),
            (.distortion, ["distortion", "overdrive", "fuzz", "saturat", "clipper", "bitcrush", "crusher", "tube", "amplifier", "amp sim", "drive"]),
            (.utility, ["gain", "trim", "pan", "stereo", "width", "phase", "meter", "analyzer", "tuner", "denoise", "noise", "repair", "voice", "utility", "channel", "matrix", "mixer", "netsend", "netreceive"])
        ]
        for (category, keywords) in rules {
            for keyword in keywords where haystack.contains(keyword) {
                return category
            }
        }
        return .other
    }

    public mutating func setOverride(_ categoryName: String?, for identifier: String) {
        let key = MumboAudioPluginChainPreset.componentIdentity(identifier, source: .audioUnit)
        let trimmed = categoryName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            overridesByIdentifier.removeValue(forKey: key)
        } else {
            overridesByIdentifier[key] = trimmed
        }
    }

    public func override(for identifier: String) -> String? {
        let key = MumboAudioPluginChainPreset.componentIdentity(identifier, source: .audioUnit)
        return overridesByIdentifier[key]
    }

    public func isCustomOverride(for identifier: String) -> Bool {
        override(for: identifier) != nil
    }

    public func resolvedCategory(
        identifier: String,
        name: String,
        subtitle: String = "",
        typeLabel: String = ""
    ) -> String {
        if let custom = override(for: identifier) {
            return custom
        }
        return Self.autoCategory(name: name, subtitle: subtitle, typeLabel: typeLabel).displayName
    }

    /// Returns all built-in categories followed by any unique custom override categories sorted alphabetically.
    public func allAvailableCategories() -> [String] {
        let builtIns = MumboPluginCategory.allCases.map(\.displayName)
        let builtInLower = Set(builtIns.map { $0.lowercased() })
        var customSet = Set<String>()
        for value in overridesByIdentifier.values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !builtInLower.contains(trimmed.lowercased()) else { continue }
            customSet.insert(trimmed)
        }
        let customs = customSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return builtIns + customs
    }
}

// MARK: - Config Migration Helpers

public enum MumboAudioRackConfigMigrator {
    public static func migrateTrackKey(_ rawKey: String) -> String {
        MumboTrackKey.migrateRawKey(rawKey)
    }

    /// Losslessly migrates legacy `"masterBus"` chain entries to `"masterBus1"`.
    /// If both exist, preserves `"masterBus1"` first and appends non-duplicate IDs from `"masterBus"`.
    public static func migrateTrackChains(_ chains: [String: [MumboTrackPlugin]]) -> [String: [MumboTrackPlugin]] {
        var migrated: [String: [MumboTrackPlugin]] = [:]
        // Process canonical keys first so explicit masterBus1 ordering wins.
        for (rawKey, plugins) in chains where rawKey != "masterBus" {
            migrated[rawKey] = plugins
        }
        if let legacyMaster = chains["masterBus"], !legacyMaster.isEmpty {
            let targetKey = MumboTrackKey.masterBus1.rawKey
            var combined = migrated[targetKey] ?? []
            var existingIDs = Set(combined.map(\.id))
            for plugin in legacyMaster where existingIDs.insert(plugin.id).inserted {
                combined.append(plugin)
            }
            migrated[targetKey] = combined
        }
        return migrated
    }

    public static func migrateSlotCounts(_ counts: [String: Int]) -> [String: Int] {
        var migrated: [String: Int] = [:]
        for (rawKey, count) in counts where rawKey != "masterBus" {
            migrated[rawKey] = MumboAudioRackConfig.clampSlotCount(count)
        }
        if let legacyCount = counts["masterBus"] {
            let targetKey = MumboTrackKey.masterBus1.rawKey
            let existing = migrated[targetKey] ?? 0
            migrated[targetKey] = MumboAudioRackConfig.clampSlotCount(max(existing, legacyCount))
        }
        return migrated
    }

    public static func migratePendingVerificationKeys(_ keys: [String]) -> [String] {
        Array(Set(keys.map(MumboTrackKey.migrateRawKey))).sorted()
    }
}

// MARK: - Plugin, Preset, and Undo Snapshot Models

public struct MumboTrackPlugin: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var subtitle: String
    public var source: MumboPluginSource
    public var identifier: String
    public var bypassed: Bool
    public var stageGain: Float
    public var mix: Float
    public var autoLoad: Bool
    public var savedParameterValues: [String: Float]

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle, source, identifier, bypassed, stageGain, mix, autoLoad, savedParameterValues
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String,
        source: MumboPluginSource = .audioUnit,
        identifier: String,
        bypassed: Bool = false,
        stageGain: Float = 1.0,
        mix: Float = 1.0,
        autoLoad: Bool = true,
        savedParameterValues: [String: Float] = [:]
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.source = source
        self.identifier = identifier
        self.bypassed = bypassed
        self.stageGain = MumboAudioRackConfig.sanitizeGain(stageGain)
        self.mix = MumboAudioRackConfig.sanitizeMix(mix)
        self.autoLoad = autoLoad
        self.savedParameterValues = savedParameterValues
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        subtitle = try container.decode(String.self, forKey: .subtitle)
        source = try container.decodeIfPresent(MumboPluginSource.self, forKey: .source) ?? .audioUnit
        identifier = try container.decode(String.self, forKey: .identifier)
        bypassed = try container.decodeIfPresent(Bool.self, forKey: .bypassed) ?? false
        let rawGain = try container.decodeIfPresent(Float.self, forKey: .stageGain) ?? 1.0
        stageGain = MumboAudioRackConfig.sanitizeGain(rawGain)
        let rawMix = try container.decodeIfPresent(Float.self, forKey: .mix) ?? 1.0
        mix = MumboAudioRackConfig.sanitizeMix(rawMix)
        autoLoad = try container.decodeIfPresent(Bool.self, forKey: .autoLoad) ?? true
        savedParameterValues = try container.decodeIfPresent([String: Float].self, forKey: .savedParameterValues) ?? [:]
    }
}

public struct MumboTrackChainPresetPlugin: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let subtitle: String
    public let source: MumboPluginSource
    public let identifier: String
    public let bypassed: Bool
    public let stageGain: Float
    public let mix: Float
    public let autoLoad: Bool
    public let savedParameterValues: [String: Float]

    enum CodingKeys: String, CodingKey {
        case name, subtitle, source, identifier, bypassed, stageGain, mix, autoLoad, savedParameterValues
    }

    public init(plugin: MumboTrackPlugin) {
        name = plugin.name
        subtitle = plugin.subtitle
        source = plugin.source
        identifier = plugin.identifier
        bypassed = plugin.bypassed
        stageGain = MumboAudioRackConfig.sanitizeGain(plugin.stageGain)
        mix = MumboAudioRackConfig.sanitizeMix(plugin.mix)
        autoLoad = plugin.autoLoad
        savedParameterValues = plugin.savedParameterValues
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        subtitle = try container.decode(String.self, forKey: .subtitle)
        source = try container.decodeIfPresent(MumboPluginSource.self, forKey: .source) ?? .audioUnit
        identifier = try container.decode(String.self, forKey: .identifier)
        bypassed = try container.decodeIfPresent(Bool.self, forKey: .bypassed) ?? false
        let rawGain = try container.decodeIfPresent(Float.self, forKey: .stageGain) ?? 1.0
        stageGain = MumboAudioRackConfig.sanitizeGain(rawGain)
        let rawMix = try container.decodeIfPresent(Float.self, forKey: .mix) ?? 1.0
        mix = MumboAudioRackConfig.sanitizeMix(rawMix)
        autoLoad = try container.decodeIfPresent(Bool.self, forKey: .autoLoad) ?? true
        savedParameterValues = try container.decodeIfPresent([String: Float].self, forKey: .savedParameterValues) ?? [:]
    }

    public func makeTrackPlugin() -> MumboTrackPlugin {
        MumboTrackPlugin(
            id: UUID().uuidString,
            name: name,
            subtitle: subtitle,
            source: source,
            identifier: identifier,
            bypassed: bypassed,
            stageGain: stageGain,
            mix: mix,
            autoLoad: autoLoad,
            savedParameterValues: savedParameterValues
        )
    }
}

public struct MumboTrackChainPresetFile: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let exportedAt: Date
    public let name: String
    public let sourceTrackKey: String
    public let sourceTrackTitle: String
    public let slotCount: Int
    public let plugins: [MumboTrackChainPresetPlugin]

    enum CodingKeys: String, CodingKey {
        case version, exportedAt, name, sourceTrackKey, sourceTrackTitle, slotCount, plugins
    }

    public init(
        version: Int = 2,
        exportedAt: Date = Date(),
        name: String,
        sourceTrackKey: String,
        sourceTrackTitle: String,
        slotCount: Int,
        plugins: [MumboTrackChainPresetPlugin]
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.name = name
        self.sourceTrackKey = MumboTrackKey.migrateRawKey(sourceTrackKey)
        self.sourceTrackTitle = sourceTrackTitle
        self.slotCount = MumboAudioRackConfig.clampSlotCount(slotCount)
        self.plugins = plugins
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        name = try container.decode(String.self, forKey: .name)
        let rawSourceKey = try container.decode(String.self, forKey: .sourceTrackKey)
        let migratedKey = MumboTrackKey.migrateRawKey(rawSourceKey)
        sourceTrackKey = migratedKey
        if rawSourceKey == "masterBus",
           let migratedTitle = MumboTrackKey(rawKey: migratedKey)?.displayTitle {
            sourceTrackTitle = migratedTitle
        } else {
            sourceTrackTitle = try container.decode(String.self, forKey: .sourceTrackTitle)
        }
        let rawSlotCount = try container.decodeIfPresent(Int.self, forKey: .slotCount) ?? MumboAudioRackConfig.defaultInsertSlots
        plugins = try container.decode([MumboTrackChainPresetPlugin].self, forKey: .plugins)
        slotCount = MumboAudioRackConfig.clampSlotCount(max(rawSlotCount, plugins.count))
    }
}

public struct MumboTrackChainUndoSnapshot: Codable, Equatable, Sendable {
    public let trackKey: String
    public let slotCount: Int
    public let plugins: [MumboTrackPlugin]
    public let capturedAt: Date

    public init(
        trackKey: String,
        slotCount: Int,
        plugins: [MumboTrackPlugin],
        capturedAt: Date = Date()
    ) {
        self.trackKey = MumboTrackKey.migrateRawKey(trackKey)
        self.slotCount = MumboAudioRackConfig.clampSlotCount(max(slotCount, plugins.count))
        self.plugins = plugins
        self.capturedAt = capturedAt
    }
}

/// Manages single-step per-track "Restore Previous Chain" undo snapshots with legacy key migration.
public struct MumboTrackChainUndoHistory: Codable, Equatable, Sendable {
    public private(set) var snapshotsByTrack: [String: MumboTrackChainUndoSnapshot]

    public init(snapshotsByTrack: [String: MumboTrackChainUndoSnapshot] = [:]) {
        var migrated: [String: MumboTrackChainUndoSnapshot] = [:]
        for (rawKey, snap) in snapshotsByTrack {
            let key = MumboTrackKey.migrateRawKey(rawKey)
            migrated[key] = MumboTrackChainUndoSnapshot(
                trackKey: key,
                slotCount: snap.slotCount,
                plugins: snap.plugins,
                capturedAt: snap.capturedAt
            )
        }
        self.snapshotsByTrack = migrated
    }

    public mutating func capture(trackKey: String, slotCount: Int, plugins: [MumboTrackPlugin], at date: Date = Date()) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        snapshotsByTrack[key] = MumboTrackChainUndoSnapshot(
            trackKey: key,
            slotCount: slotCount,
            plugins: plugins,
            capturedAt: date
        )
    }

    public mutating func pop(for trackKey: String) -> MumboTrackChainUndoSnapshot? {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return snapshotsByTrack.removeValue(forKey: key)
    }

    public func peek(for trackKey: String) -> MumboTrackChainUndoSnapshot? {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return snapshotsByTrack[key]
    }

    public func canRestore(for trackKey: String) -> Bool {
        peek(for: trackKey) != nil
    }
}

public struct MumboAudioPluginChainPreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var slotCount: Int
    public var plugins: [MumboTrackPlugin]

    public init(
        id: String = UUID().uuidString,
        name: String,
        slotCount: Int,
        plugins: [MumboTrackPlugin]
    ) {
        self.id = id
        self.name = name
        self.slotCount = MumboAudioRackConfig.clampSlotCount(max(slotCount, plugins.count))
        self.plugins = plugins
    }

    public init(file: MumboTrackChainPresetFile) {
        id = UUID().uuidString
        name = file.name
        plugins = file.plugins.map { $0.makeTrackPlugin() }
        slotCount = MumboAudioRackConfig.clampSlotCount(max(file.slotCount, plugins.count))
    }

    public func makeFile(sourceTrackKey: String, sourceTrackTitle: String) -> MumboTrackChainPresetFile {
        let migratedKey = MumboTrackKey.migrateRawKey(sourceTrackKey)
        return MumboTrackChainPresetFile(
            version: 2,
            exportedAt: Date(),
            name: name,
            sourceTrackKey: migratedKey,
            sourceTrackTitle: sourceTrackTitle,
            slotCount: slotCount,
            plugins: plugins.map(MumboTrackChainPresetPlugin.init(plugin:))
        )
    }

    public static func uniqueName(_ requested: String, existing: [Self]) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Untitled Preset" : trimmed
        let existingNames = Set(existing.map { $0.name.lowercased() })
        guard existingNames.contains(base.lowercased()) else { return base }
        var suffix = 2
        while existingNames.contains("\(base) \(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }

    /// Produces independent plugin instances on each preset application.
    public func makePlugins() -> [MumboTrackPlugin] {
        plugins.map { plugin in
            MumboTrackPlugin(
                id: UUID().uuidString,
                name: plugin.name,
                subtitle: plugin.subtitle,
                source: plugin.source,
                identifier: plugin.identifier,
                bypassed: plugin.bypassed,
                stageGain: plugin.stageGain,
                mix: plugin.mix,
                autoLoad: plugin.autoLoad,
                savedParameterValues: plugin.savedParameterValues
            )
        }
    }

    public func matches(_ chain: [MumboTrackPlugin]) -> Bool {
        guard chain.count == plugins.count else { return false }
        return zip(plugins, chain).allSatisfy { expected, actual in
            guard expected.source == actual.source,
                  Self.componentIdentity(expected.identifier, source: expected.source)
                    == Self.componentIdentity(actual.identifier, source: actual.source),
                  expected.bypassed == actual.bypassed,
                  Self.nearlyEqual(expected.stageGain, actual.stageGain),
                  Self.nearlyEqual(expected.mix, actual.mix),
                  expected.autoLoad == actual.autoLoad else {
                return false
            }
            if expected.savedParameterValues.keys.sorted() != actual.savedParameterValues.keys.sorted() {
                return false
            }
            return expected.savedParameterValues.allSatisfy { key, value in
                guard let actualValue = actual.savedParameterValues[key] else { return false }
                return Self.nearlyEqual(value, actualValue)
            }
        }
    }

    public func isAvailable(in identifiers: Set<String>) -> Bool {
        let available = Set(identifiers.map { Self.componentIdentity($0, source: .audioUnit) })
        return plugins.filter { $0.source == .audioUnit }.allSatisfy {
            available.contains(Self.componentIdentity($0.identifier, source: .audioUnit))
        }
    }

    public static func componentIdentity(_ identifier: String, source: MumboPluginSource) -> String {
        guard source == .audioUnit else { return identifier }
        let parts = identifier.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "au",
              let type = UInt32(parts[1]),
              let subtype = UInt32(parts[2]),
              let manufacturer = UInt32(parts[3]) else { return identifier }
        return "au:\(type):\(subtype):\(manufacturer)"
    }

    private static func nearlyEqual(_ lhs: Float, _ rhs: Float) -> Bool {
        guard lhs.isFinite, rhs.isFinite else { return false }
        return abs(lhs - rhs) <= max(0.00001, max(abs(lhs), abs(rhs)) * 0.00001)
    }
}

// MARK: - Rack Meter Snapshot

public struct MumboAudioRackMeterSnapshot: Equatable, Sendable {
    public let inputRMS: Float
    public let inputPeak: Float
    public let outputRMS: Float
    public let outputPeak: Float
    public let activeInputPlugins: Int
    public let activeMasterPlugins: Int
    public let sampleRateHz: Int
    public let bufferFrames: Int
    public let sidetoneRMS: Float
    public let sidetonePeak: Float
    public let activeSidetonePlugins: Int
    public let masterBus2RMS: Float
    public let masterBus2Peak: Float
    public let activeMasterBus2Plugins: Int
    public let sidetoneEnabled: Bool
    public let masterBus1Enabled: Bool
    public let masterBus2Enabled: Bool
    public let inputPreFaderRMS: Float
    public let masterBus1DuckGain: Float
    public let masterBus2DuckGain: Float
    public let masterBus1SidechainActive: Bool
    public let masterBus2SidechainActive: Bool

    public static let empty = MumboAudioRackMeterSnapshot()

    public init(
        inputRMS: Float = 0,
        inputPeak: Float = 0,
        outputRMS: Float = 0,
        outputPeak: Float = 0,
        activeInputPlugins: Int = 0,
        activeMasterPlugins: Int = 0,
        sampleRateHz: Int = 48_000,
        bufferFrames: Int = 480,
        sidetoneRMS: Float = 0,
        sidetonePeak: Float = 0,
        activeSidetonePlugins: Int = 0,
        masterBus2RMS: Float = 0,
        masterBus2Peak: Float = 0,
        activeMasterBus2Plugins: Int = 0,
        sidetoneEnabled: Bool = false,
        masterBus1Enabled: Bool = true,
        masterBus2Enabled: Bool = false,
        inputPreFaderRMS: Float = 0,
        masterBus1DuckGain: Float = 1.0,
        masterBus2DuckGain: Float = 1.0,
        masterBus1SidechainActive: Bool = false,
        masterBus2SidechainActive: Bool = false
    ) {
        self.inputRMS = inputRMS
        self.inputPeak = inputPeak
        self.outputRMS = outputRMS
        self.outputPeak = outputPeak
        self.activeInputPlugins = activeInputPlugins
        self.activeMasterPlugins = activeMasterPlugins
        self.sampleRateHz = sampleRateHz
        self.bufferFrames = bufferFrames
        self.sidetoneRMS = sidetoneRMS
        self.sidetonePeak = sidetonePeak
        self.activeSidetonePlugins = activeSidetonePlugins
        self.masterBus2RMS = masterBus2RMS
        self.masterBus2Peak = masterBus2Peak
        self.activeMasterBus2Plugins = activeMasterBus2Plugins
        self.sidetoneEnabled = sidetoneEnabled
        self.masterBus1Enabled = masterBus1Enabled
        self.masterBus2Enabled = masterBus2Enabled
        self.inputPreFaderRMS = inputPreFaderRMS
        self.masterBus1DuckGain = masterBus1DuckGain
        self.masterBus2DuckGain = masterBus2DuckGain
        self.masterBus1SidechainActive = masterBus1SidechainActive
        self.masterBus2SidechainActive = masterBus2SidechainActive
    }
}

// MARK: - Safe-Mode Startup Crash Recovery

public struct MumboAudioPluginStartupRecoveryContext: Equatable, Sendable {
    public let shouldOfferSafeMode: Bool
    public let pendingTrackKeys: [String]

    public init(shouldOfferSafeMode: Bool, pendingTrackKeys: [String]) {
        self.shouldOfferSafeMode = shouldOfferSafeMode
        self.pendingTrackKeys = MumboAudioRackConfigMigrator.migratePendingVerificationKeys(pendingTrackKeys)
    }
}

public final class MumboSafeModeRecoveryStore: @unchecked Sendable {
    public static let defaultPendingKey = "mumbo.audioRack.pendingVerification.v1"
    public static let defaultLifecycleKey = "mumbo.audioRack.lastLifecycleState.v1"
    public static let verificationIntervalSeconds: TimeInterval = 5.0

    public enum LifecycleState: String, Sendable {
        case active
        case inactive
        case background
        case terminating

        public var isCrashCandidate: Bool {
            switch self {
            case .active, .inactive: return true
            case .background, .terminating: return false
            }
        }
    }

    private let userDefaults: UserDefaults
    private let pendingKey: String
    private let lifecycleKey: String

    public init(
        userDefaults: UserDefaults = .standard,
        pendingKey: String = MumboSafeModeRecoveryStore.defaultPendingKey,
        lifecycleKey: String = MumboSafeModeRecoveryStore.defaultLifecycleKey
    ) {
        self.userDefaults = userDefaults
        self.pendingKey = pendingKey
        self.lifecycleKey = lifecycleKey
    }

    public func beginVerification(for trackKeys: [String]) {
        let unique = MumboAudioRackConfigMigrator.migratePendingVerificationKeys(trackKeys)
        if unique.isEmpty {
            userDefaults.removeObject(forKey: pendingKey)
        } else {
            userDefaults.set(unique, forKey: pendingKey)
            userDefaults.set(LifecycleState.active.rawValue, forKey: lifecycleKey)
        }
    }

    public func markVerificationSucceeded() {
        userDefaults.removeObject(forKey: pendingKey)
    }

    public func recordLifecycleState(_ state: LifecycleState) {
        userDefaults.set(state.rawValue, forKey: lifecycleKey)
    }

    public func evaluateStartupRecovery() -> MumboAudioPluginStartupRecoveryContext {
        let rawPending = userDefaults.stringArray(forKey: pendingKey) ?? []
        let pending = MumboAudioRackConfigMigrator.migratePendingVerificationKeys(rawPending)
        guard !pending.isEmpty else {
            return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: false, pendingTrackKeys: [])
        }
        let state = userDefaults.string(forKey: lifecycleKey).flatMap(LifecycleState.init(rawValue:))
        let isCrashCandidate = state?.isCrashCandidate ?? true
        if !isCrashCandidate {
            userDefaults.removeObject(forKey: pendingKey)
            return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: false, pendingTrackKeys: [])
        }
        if pending != rawPending {
            userDefaults.set(pending, forKey: pendingKey)
        }
        return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: true, pendingTrackKeys: pending)
    }
}
