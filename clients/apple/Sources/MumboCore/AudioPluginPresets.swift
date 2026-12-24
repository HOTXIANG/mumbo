import Foundation

// MARK: - Audio Plugin Rack Core Models (Zero LiveKit imports)

public enum MumboPluginSource: String, Codable, Equatable, Hashable, Sendable {
    case audioUnit
}

public enum MumboTrackKey: Equatable, Hashable, Sendable {
    case input
    case masterBus
    case remoteUser(identity: String)

    public var rawKey: String {
        switch self {
        case .input: return "input"
        case .masterBus: return "masterBus"
        case let .remoteUser(identity): return "remote:\(identity)"
        }
    }

    public var displayTitle: String {
        switch self {
        case .input: return "Input Track (Mic)"
        case .masterBus: return "Master Bus (Output)"
        case let .remoteUser(identity): return "User: \(identity)"
        }
    }

    public init?(rawKey: String) {
        if rawKey == "input" {
            self = .input
        } else if rawKey == "masterBus" {
            self = .masterBus
        } else if rawKey.hasPrefix("remote:") {
            let identity = String(rawKey.dropFirst("remote:".count))
            guard !identity.isEmpty else { return nil }
            self = .remoteUser(identity: identity)
        } else {
            return nil
        }
    }
}

public struct MumboTrackPlugin: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var subtitle: String
    public var source: MumboPluginSource
    public var identifier: String
    public var bypassed: Bool
    public var stageGain: Float
    public var autoLoad: Bool
    public var savedParameterValues: [String: Float]

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle, source, identifier, bypassed, stageGain, autoLoad, savedParameterValues
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String,
        source: MumboPluginSource = .audioUnit,
        identifier: String,
        bypassed: Bool = false,
        stageGain: Float = 1.0,
        autoLoad: Bool = true,
        savedParameterValues: [String: Float] = [:]
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.source = source
        self.identifier = identifier
        self.bypassed = bypassed
        self.stageGain = stageGain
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
        stageGain = try container.decodeIfPresent(Float.self, forKey: .stageGain) ?? 1.0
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
    public let autoLoad: Bool
    public let savedParameterValues: [String: Float]

    public init(plugin: MumboTrackPlugin) {
        name = plugin.name
        subtitle = plugin.subtitle
        source = plugin.source
        identifier = plugin.identifier
        bypassed = plugin.bypassed
        stageGain = plugin.stageGain
        autoLoad = plugin.autoLoad
        savedParameterValues = plugin.savedParameterValues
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

    public init(
        version: Int = 1,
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
        self.sourceTrackKey = sourceTrackKey
        self.sourceTrackTitle = sourceTrackTitle
        self.slotCount = slotCount
        self.plugins = plugins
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
        self.slotCount = slotCount
        self.plugins = plugins
    }

    public init(file: MumboTrackChainPresetFile) {
        id = UUID().uuidString
        name = file.name
        slotCount = file.slotCount
        plugins = file.plugins.map { $0.makeTrackPlugin() }
    }

    public func makeFile(sourceTrackKey: String, sourceTrackTitle: String) -> MumboTrackChainPresetFile {
        MumboTrackChainPresetFile(
            version: 1,
            exportedAt: Date(),
            name: name,
            sourceTrackKey: sourceTrackKey,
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

    public static let empty = MumboAudioRackMeterSnapshot(
        inputRMS: 0,
        inputPeak: 0,
        outputRMS: 0,
        outputPeak: 0,
        activeInputPlugins: 0,
        activeMasterPlugins: 0,
        sampleRateHz: 48_000,
        bufferFrames: 480
    )

    public init(
        inputRMS: Float = 0,
        inputPeak: Float = 0,
        outputRMS: Float = 0,
        outputPeak: Float = 0,
        activeInputPlugins: Int = 0,
        activeMasterPlugins: Int = 0,
        sampleRateHz: Int = 48_000,
        bufferFrames: Int = 480
    ) {
        self.inputRMS = inputRMS
        self.inputPeak = inputPeak
        self.outputRMS = outputRMS
        self.outputPeak = outputPeak
        self.activeInputPlugins = activeInputPlugins
        self.activeMasterPlugins = activeMasterPlugins
        self.sampleRateHz = sampleRateHz
        self.bufferFrames = bufferFrames
    }
}

// MARK: - Safe-Mode Startup Crash Recovery

public struct MumboAudioPluginStartupRecoveryContext: Equatable, Sendable {
    public let shouldOfferSafeMode: Bool
    public let pendingTrackKeys: [String]

    public init(shouldOfferSafeMode: Bool, pendingTrackKeys: [String]) {
        self.shouldOfferSafeMode = shouldOfferSafeMode
        self.pendingTrackKeys = pendingTrackKeys
    }
}

public final class MumboSafeModeRecoveryStore: @unchecked Sendable {
    public static let defaultPendingKey = "mumbo.audioRack.pendingVerification.v1"
    public static let defaultLifecycleKey = "mumbo.audioRack.lastLifecycleState.v1"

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
        let unique = Array(Set(trackKeys)).sorted()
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
        let pending = userDefaults.stringArray(forKey: pendingKey) ?? []
        guard !pending.isEmpty else {
            return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: false, pendingTrackKeys: [])
        }
        let state = userDefaults.string(forKey: lifecycleKey).flatMap(LifecycleState.init(rawValue:))
        let isCrashCandidate = state?.isCrashCandidate ?? true
        if !isCrashCandidate {
            userDefaults.removeObject(forKey: pendingKey)
            return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: false, pendingTrackKeys: [])
        }
        return MumboAudioPluginStartupRecoveryContext(shouldOfferSafeMode: true, pendingTrackKeys: pending)
    }
}
