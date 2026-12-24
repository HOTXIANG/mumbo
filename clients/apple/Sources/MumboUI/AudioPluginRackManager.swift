import AVFoundation
import Combine
import Foundation
import MumboCore

public enum MumboAudioUnitHostSecurity {
    public static let incompatibleMessage =
        "This Audio Unit cannot be loaded safely. Use an AUv3 or sandbox-safe plugin."

    public static func canHostSecurely(_ component: AVAudioUnitComponent) -> Bool {
        #if os(macOS)
        let flags = component.audioComponentDescription.componentFlags
        let isAudioUnitV3 = (flags & AudioComponentFlags.isV3AudioUnit.rawValue) != 0
        return component.isSandboxSafe || isAudioUnitV3
        #else
        return true
        #endif
    }

    public static func canHostSecurely(_ description: AudioComponentDescription) -> Bool {
        #if os(macOS)
        let matches = AVAudioUnitComponentManager.shared().components(matching: description)
        return !matches.isEmpty && matches.allSatisfy(canHostSecurely)
        #else
        return true
        #endif
    }
}

public struct MumboDiscoveredPlugin: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let typeLabel: String
    public let isSandboxSafe: Bool

    public var subtitle: String {
        "\(manufacturer) · \(typeLabel)"
    }
}

public struct MumboPluginParameterInfo: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public let name: String
    public let minValue: Float
    public let maxValue: Float
    public let value: Float
}

/// Manages discovered AU/AUv3 effects, per-track plugin chains, parameter snapshots,
/// preset persistence/import/export, auto-bypass recovery, and safe-mode startup.
/// Completely decoupled from `LiveKit` via `onSyncTrackAudioUnits`.
@MainActor
public final class AudioPluginRackManager: ObservableObject {
    public static let shared = AudioPluginRackManager()

    private static let chainsKey = "mumbo.audioRack.chains.v1"
    private static let presetsKey = "mumbo.audioRack.presets.v1"

    @Published public var pluginChainByTrack: [String: [MumboTrackPlugin]] = [:]
    @Published public private(set) var loadedAudioUnits: [String: AVAudioUnit] = [:]
    @Published public private(set) var loadingPluginIDs: Set<String> = []
    @Published public private(set) var lastLoadErrorByPlugin: [String: String] = [:]
    @Published public private(set) var parameterStateByPlugin: [String: [MumboPluginParameterInfo]] = [:]
    @Published public private(set) var discoveredPlugins: [MumboDiscoveredPlugin] = []
    @Published public var presets: [MumboAudioPluginChainPreset] = []
    @Published public private(set) var isSafeModeActive: Bool = false
    @Published public private(set) var autoBypassedPluginIDs: Set<String> = []

    /// Wired by `MumboApp` to `LiveKitAudioRackBridge.shared.syncTrack(...)`.
    public var onSyncTrackAudioUnits: ((String, [AVAudioUnit], [Float], [String]) -> Void)?
    public var onSafeModeChanged: ((Bool) -> Void)?

    public let recoveryStore: MumboSafeModeRecoveryStore
    private let userDefaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults = .standard,
        recoveryStore: MumboSafeModeRecoveryStore = MumboSafeModeRecoveryStore()
    ) {
        self.userDefaults = userDefaults
        self.recoveryStore = recoveryStore
        loadState()
    }

    public func startupRecoveryContext() -> MumboAudioPluginStartupRecoveryContext {
        recoveryStore.evaluateStartupRecovery()
    }

    public func initializeOnStartup(useSafeMode: Bool) async {
        isSafeModeActive = useSafeMode
        onSafeModeChanged?(useSafeMode)
        discoverPlugins()

        if useSafeMode {
            recoveryStore.markVerificationSucceeded()
            syncAllTracks()
            return
        }

        let trackKeys = [MumboTrackKey.input.rawKey, MumboTrackKey.masterBus.rawKey]
        let nonEmptyTracks = trackKeys.filter { !(pluginChainByTrack[$0] ?? []).isEmpty }
        if !nonEmptyTracks.isEmpty {
            recoveryStore.beginVerification(for: nonEmptyTracks)
        }

        for trackKey in nonEmptyTracks {
            for plugin in (pluginChainByTrack[trackKey] ?? []) where plugin.autoLoad && !plugin.bypassed {
                await instantiatePlugin(plugin, on: trackKey)
            }
            syncTrack(trackKey)
        }

        recoveryStore.markVerificationSucceeded()
    }

    public func exitSafeMode() async {
        isSafeModeActive = false
        onSafeModeChanged?(false)
        await initializeOnStartup(useSafeMode: false)
    }

    // MARK: - Discovery

    public func discoverPlugins() {
        let types: [(OSType, String)] = [
            (kAudioUnitType_Effect, "Effect"),
            (kAudioUnitType_MusicEffect, "Music Effect")
        ]
        var results: [MumboDiscoveredPlugin] = []
        var seen = Set<String>()

        for (type, label) in types {
            let desc = AudioComponentDescription(
                componentType: type,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            let components = AVAudioUnitComponentManager.shared().components(matching: desc)
            for component in components {
                let d = component.audioComponentDescription
                let id = "au:\(d.componentType):\(d.componentSubType):\(d.componentManufacturer)"
                guard !seen.contains(id) else { continue }
                seen.insert(id)

                let safe = MumboAudioUnitHostSecurity.canHostSecurely(component)
                #if os(macOS)
                guard safe else { continue }
                #endif
                results.append(
                    MumboDiscoveredPlugin(
                        id: id,
                        name: component.name,
                        manufacturer: component.manufacturerName,
                        typeLabel: label,
                        isSandboxSafe: safe
                    )
                )
            }
        }

        discoveredPlugins = results.sorted {
            let mfg = $0.manufacturer.localizedCaseInsensitiveCompare($1.manufacturer)
            if mfg != .orderedSame { return mfg == .orderedAscending }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - Slot Management

    public func plugins(for trackKey: String) -> [MumboTrackPlugin] {
        pluginChainByTrack[trackKey] ?? []
    }

    public func addPlugin(_ discovered: MumboDiscoveredPlugin, to trackKey: String) async {
        let plugin = MumboTrackPlugin(
            name: discovered.name,
            subtitle: discovered.subtitle,
            source: .audioUnit,
            identifier: discovered.id
        )
        pluginChainByTrack[trackKey, default: []].append(plugin)
        saveChains()
        if !isSafeModeActive {
            await instantiatePlugin(plugin, on: trackKey)
        }
        syncTrack(trackKey)
    }

    public func removePlugin(id: String, from trackKey: String) {
        pluginChainByTrack[trackKey]?.removeAll { $0.id == id }
        let removedUnit = loadedAudioUnits.removeValue(forKey: id)
        parameterStateByPlugin.removeValue(forKey: id)
        lastLoadErrorByPlugin.removeValue(forKey: id)
        autoBypassedPluginIDs.remove(id)
        saveChains()
        syncTrack(trackKey)
        // Detach from the live DSP chain before deallocating render resources.
        removedUnit?.auAudioUnit.deallocateRenderResources()
    }

    public func movePlugin(in trackKey: String, from source: IndexSet, to destination: Int) {
        guard var list = pluginChainByTrack[trackKey] else { return }
        list.move(fromOffsets: source, toOffset: destination)
        pluginChainByTrack[trackKey] = list
        saveChains()
        syncTrack(trackKey)
    }

    public func toggleBypass(pluginID: String, on trackKey: String) {
        guard var list = pluginChainByTrack[trackKey],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].bypassed.toggle()
        if !list[idx].bypassed {
            autoBypassedPluginIDs.remove(pluginID)
        }
        pluginChainByTrack[trackKey] = list
        saveChains()
        syncTrack(trackKey)
    }

    public func setStageGain(_ gain: Float, for pluginID: String, on trackKey: String) {
        guard var list = pluginChainByTrack[trackKey],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].stageGain = max(0.0, min(4.0, gain))
        pluginChainByTrack[trackKey] = list
        saveChains()
        syncTrack(trackKey)
    }

    public func handleAutoBypass(trackKey: String, pluginID: String) {
        autoBypassedPluginIDs.insert(pluginID)
        guard var list = pluginChainByTrack[trackKey],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].bypassed = true
        pluginChainByTrack[trackKey] = list
        saveChains()
    }

    // MARK: - Parameters

    public func setParameterValue(_ value: Float, address: UInt64, for pluginID: String, on trackKey: String) {
        guard let unit = loadedAudioUnits[pluginID],
              let param = unit.auAudioUnit.parameterTree?.parameter(withAddress: address) else { return }
        param.value = value
        refreshParameters(for: pluginID)

        if var list = pluginChainByTrack[trackKey],
           let idx = list.firstIndex(where: { $0.id == pluginID }) {
            list[idx].savedParameterValues[String(address)] = param.value
            pluginChainByTrack[trackKey] = list
            saveChains()
        }
    }

    public func refreshParameters(for pluginID: String) {
        guard let unit = loadedAudioUnits[pluginID],
              let tree = unit.auAudioUnit.parameterTree else {
            parameterStateByPlugin[pluginID] = []
            return
        }
        parameterStateByPlugin[pluginID] = tree.allParameters.prefix(64).map { param in
            MumboPluginParameterInfo(
                id: param.address,
                name: param.displayName,
                minValue: param.minValue,
                maxValue: max(param.minValue + 0.0001, param.maxValue),
                value: param.value
            )
        }
    }

    // MARK: - Presets

    public func savePreset(name: String, from trackKey: String) {
        let chain = plugins(for: trackKey)
        let unique = MumboAudioPluginChainPreset.uniqueName(name, existing: presets)
        let preset = MumboAudioPluginChainPreset(name: unique, slotCount: chain.count, plugins: chain)
        presets.append(preset)
        savePresets()
    }

    public func applyPreset(_ preset: MumboAudioPluginChainPreset, to trackKey: String) async {
        // Detach existing units from the live DSP chain before deallocating render resources.
        var removedUnits: [AVAudioUnit] = []
        for old in plugins(for: trackKey) {
            if let unit = loadedAudioUnits.removeValue(forKey: old.id) {
                removedUnits.append(unit)
            }
            parameterStateByPlugin.removeValue(forKey: old.id)
        }
        let fresh = preset.makePlugins()
        pluginChainByTrack[trackKey] = fresh
        saveChains()
        syncTrack(trackKey)
        for unit in removedUnits {
            unit.auAudioUnit.deallocateRenderResources()
        }
        if !isSafeModeActive {
            for plugin in fresh where plugin.autoLoad && !plugin.bypassed {
                await instantiatePlugin(plugin, on: trackKey)
            }
        }
        syncTrack(trackKey)
    }

    public func deletePreset(id: String) {
        presets.removeAll { $0.id == id }
        savePresets()
    }

    public func exportPresetJSON(_ preset: MumboAudioPluginChainPreset, from trackKey: String) throws -> Data {
        let title = MumboTrackKey(rawKey: trackKey)?.displayTitle ?? trackKey
        let file = preset.makeFile(sourceTrackKey: trackKey, sourceTrackTitle: title)
        let prettyEncoder = JSONEncoder()
        prettyEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        prettyEncoder.dateEncodingStrategy = .iso8601
        return try prettyEncoder.encode(file)
    }

    public func importPresetJSON(_ data: Data) throws -> MumboAudioPluginChainPreset {
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let file = try isoDecoder.decode(MumboTrackChainPresetFile.self, from: data)
        let unique = MumboAudioPluginChainPreset.uniqueName(file.name, existing: presets)
        var preset = MumboAudioPluginChainPreset(file: file)
        preset.name = unique
        presets.append(preset)
        savePresets()
        return preset
    }

    // MARK: - AU Instantiation & Sync

    private func instantiatePlugin(_ plugin: MumboTrackPlugin, on trackKey: String) async {
        guard let desc = parseComponentDescription(plugin.identifier) else {
            lastLoadErrorByPlugin[plugin.id] = "Invalid Audio Unit identifier."
            return
        }
        guard MumboAudioUnitHostSecurity.canHostSecurely(desc) else {
            lastLoadErrorByPlugin[plugin.id] = MumboAudioUnitHostSecurity.incompatibleMessage
            return
        }

        loadingPluginIDs.insert(plugin.id)
        defer { loadingPluginIDs.remove(plugin.id) }

        do {
            let unit = try await AVAudioUnit.instantiate(with: desc, options: .loadOutOfProcess)
            if let tree = unit.auAudioUnit.parameterTree {
                for (key, value) in plugin.savedParameterValues {
                    if let address = UInt64(key), let param = tree.parameter(withAddress: address) {
                        param.value = value
                    }
                }
            }
            loadedAudioUnits[plugin.id] = unit
            lastLoadErrorByPlugin.removeValue(forKey: plugin.id)
            refreshParameters(for: plugin.id)
        } catch {
            lastLoadErrorByPlugin[plugin.id] = error.localizedDescription
        }
    }

    private func syncAllTracks() {
        syncTrack(MumboTrackKey.input.rawKey)
        syncTrack(MumboTrackKey.masterBus.rawKey)
    }

    private func syncTrack(_ trackKey: String) {
        guard !isSafeModeActive else {
            onSyncTrackAudioUnits?(trackKey, [], [], [])
            return
        }
        var units: [AVAudioUnit] = []
        var gains: [Float] = []
        var ids: [String] = []
        for plugin in plugins(for: trackKey) where !plugin.bypassed {
            if let unit = loadedAudioUnits[plugin.id] {
                units.append(unit)
                gains.append(plugin.stageGain)
                ids.append(plugin.id)
            }
        }
        onSyncTrackAudioUnits?(trackKey, units, gains, ids)
    }

    private func parseComponentDescription(_ identifier: String) -> AudioComponentDescription? {
        let parts = identifier.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "au",
              let type = UInt32(parts[1]),
              let subtype = UInt32(parts[2]),
              let manufacturer = UInt32(parts[3]) else { return nil }
        return AudioComponentDescription(
            componentType: type,
            componentSubType: subtype,
            componentManufacturer: manufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    // MARK: - Persistence

    private func loadState() {
        if let data = userDefaults.data(forKey: Self.chainsKey),
           let decoded = try? decoder.decode([String: [MumboTrackPlugin]].self, from: data) {
            pluginChainByTrack = decoded
        }
        if let data = userDefaults.data(forKey: Self.presetsKey),
           let decoded = try? decoder.decode([MumboAudioPluginChainPreset].self, from: data) {
            presets = decoded
        }
    }

    private func saveChains() {
        if let data = try? encoder.encode(pluginChainByTrack) {
            userDefaults.set(data, forKey: Self.chainsKey)
        }
    }

    private func savePresets() {
        if let data = try? encoder.encode(presets) {
            userDefaults.set(data, forKey: Self.presetsKey)
        }
    }
}
