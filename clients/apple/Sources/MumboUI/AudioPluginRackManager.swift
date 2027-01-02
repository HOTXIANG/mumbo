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

/// Manages discovered AU/AUv3 effects across the 4 fixed DAW tracks
/// (`input`, `sidetone`, `masterBus1`, `masterBus2`), variable insert slots (`8` default, `100` max),
/// cycle-safe `TrackSendRoute`s, parameter snapshots, presets, one-click chain undo,
/// auto-bypass recovery, and 5-second sentinel Safe Mode startup.
/// Completely decoupled from `LiveKit` via sync closures.
@MainActor
public final class AudioPluginRackManager: ObservableObject, MumboRemotePluginObserver {
    public static let shared = AudioPluginRackManager()

    private static let chainsKey = "mumbo.audioRack.chains.v1"
    private static let slotCountsKey = "mumbo.audioRack.slotCounts.v1"
    private static let sendRoutesKey = "mumbo.audioRack.sendRoutes.v1"
    private static let presetsKey = "mumbo.audioRack.presets.v1"
    private static let previousChainsKey = "mumbo.audioRack.previousChains.v1"
    private static let pluginCategoriesKey = "mumbo.audioRack.pluginCategories.v1"
    private static let duckingConfigKey = "mumbo.audioRack.duckingConfig.v1"

    @Published public var pluginChainByTrack: [String: [MumboTrackPlugin]] = [:] {
        didSet { notifyEnabledRemotePluginIdentitiesIfChanged() }
    }
    @Published public private(set) var slotCountByTrack: [String: Int] = [:]
    @Published public private(set) var sendRoutes: [TrackSendRoute] = []
    @Published public private(set) var previousChainByTrack: [String: MumboTrackChainUndoSnapshot] = [:]
    @Published public private(set) var categoryStore: MumboPluginCategoryStore = MumboPluginCategoryStore()
    @Published public private(set) var sidechainDuckingConfig: MumboSidechainDuckingConfig = .default
    @Published public private(set) var loadedAudioUnits: [String: AVAudioUnit] = [:]
    @Published public private(set) var loadingPluginIDs: Set<String> = []
    @Published public private(set) var lastLoadErrorByPlugin: [String: String] = [:]
    @Published public private(set) var lastSendError: String?
    @Published public private(set) var parameterStateByPlugin: [String: [MumboPluginParameterInfo]] = [:]
    @Published public private(set) var discoveredPlugins: [MumboDiscoveredPlugin] = []
    @Published public var presets: [MumboAudioPluginChainPreset] = []
    @Published public private(set) var isSafeModeActive: Bool = false {
        didSet { notifyEnabledRemotePluginIdentitiesIfChanged() }
    }
    @Published public private(set) var autoBypassedPluginIDs: Set<String> = []

    /// Wired by `MumboApp` to `LiveKitAudioRackBridge.shared.syncTrack(...)`.
    public var onSyncTrackAudioUnits: ((String, [AVAudioUnit], [Float], [String]) -> Void)?
    /// Preferred sync hook carrying per-slot wet/dry `mix` values (`0.0–1.0`).
    public var onSyncTrackAudioUnitsWithMix: ((String, [AVAudioUnit], [Float], [String], [Float]) -> Void)?
    /// Wired by `MumboApp` to `LiveKitAudioRackBridge.shared.syncRoutes(...)`.
    public var onSyncSendRoutes: (([TrackSendRoute]) -> Void)?
    /// Wired by `MumboApp` to `LiveKitAudioRackBridge.shared.syncDuckingConfig(...)`.
    public var onSyncSidechainDucking: ((MumboSidechainDuckingConfig) -> Void)?
    public var onSafeModeChanged: ((Bool) -> Void)?
    /// Narrow Core-side observer callback invoked whenever the set of remote user identities
    /// with at least one enabled (non-bypassed) plugin on `MumboTrackKey.remoteUser(identity:)` changes.
    public var onEnabledRemotePluginIdentitiesChange: ((Set<String>) -> Void)?
    private var lastNotifiedEnabledRemotePluginIdentities: Set<String> = []

    public var enabledRemotePluginIdentities: Set<String> {
        guard !isSafeModeActive else { return [] }
        var result: Set<String> = []
        for (rawKey, plugins) in pluginChainByTrack {
            guard case let .remoteUser(identity) = MumboTrackKey(rawKey: rawKey) else {
                continue
            }
            if plugins.contains(where: { !$0.bypassed }) {
                result.insert(identity)
            }
        }
        return result
    }

    private func notifyEnabledRemotePluginIdentitiesIfChanged() {
        let next = enabledRemotePluginIdentities
        guard next != lastNotifiedEnabledRemotePluginIdentities else { return }
        lastNotifiedEnabledRemotePluginIdentities = next
        onEnabledRemotePluginIdentitiesChange?(next)
    }

    public let recoveryStore: MumboSafeModeRecoveryStore
    private let userDefaults: UserDefaults
    private let verificationDelay: Duration
    private var verificationTask: Task<Void, Never>?
    private var undoHistory = MumboTrackChainUndoHistory()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults = .standard,
        recoveryStore: MumboSafeModeRecoveryStore = MumboSafeModeRecoveryStore(),
        verificationDelay: Duration = .seconds(5)
    ) {
        self.userDefaults = userDefaults
        self.recoveryStore = recoveryStore
        self.verificationDelay = verificationDelay
        loadState()
    }

    public func startupRecoveryContext() -> MumboAudioPluginStartupRecoveryContext {
        recoveryStore.evaluateStartupRecovery()
    }

    public func recordLifecycleState(_ state: MumboSafeModeRecoveryStore.LifecycleState) {
        recoveryStore.recordLifecycleState(state)
    }

    public func initializeOnStartup(useSafeMode: Bool) async {
        cancelVerificationTimer()
        isSafeModeActive = useSafeMode
        onSafeModeChanged?(useSafeMode)
        discoverPlugins()

        if useSafeMode {
            // Preserve all saved chains/routes/presets intact so the user can edit them,
            // while clearing live DSP chains so crashing plugins are never loaded.
            recoveryStore.markVerificationSucceeded()
            onSyncSidechainDucking?(.disabled)
            onSyncSendRoutes?([])
            syncAllTracks()
            return
        }

        let trackKeys = MumboTrackKey.fixedTracks.map(\.rawKey)
        let nonEmptyTracks = trackKeys.filter { !(pluginChainByTrack[$0] ?? []).isEmpty }
        if !nonEmptyTracks.isEmpty {
            recoveryStore.beginVerification(for: nonEmptyTracks)
        }

        onSyncSidechainDucking?(sidechainDuckingConfig)
        onSyncSendRoutes?(sendRoutes)

        for trackKey in nonEmptyTracks {
            for plugin in (pluginChainByTrack[trackKey] ?? []) where plugin.autoLoad && !plugin.bypassed {
                await instantiatePlugin(plugin, on: trackKey)
            }
            syncTrack(trackKey)
        }

        if !nonEmptyTracks.isEmpty {
            scheduleVerificationCompletion()
        } else {
            recoveryStore.markVerificationSucceeded()
        }
    }

    public func exitSafeMode() async {
        isSafeModeActive = false
        onSafeModeChanged?(false)
        await initializeOnStartup(useSafeMode: false)
    }

    // MARK: - 5s Verification Sentinel

    private func scheduleVerificationCompletion() {
        cancelVerificationTimer()
        let delay = verificationDelay
        verificationTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            guard let self, !self.isSafeModeActive else { return }
            self.recoveryStore.markVerificationSucceeded()
            self.verificationTask = nil
        }
    }

    private func cancelVerificationTimer() {
        verificationTask?.cancel()
        verificationTask = nil
    }

    private func beginVerificationIfNeeded(for trackKey: String) {
        guard !isSafeModeActive else { return }
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let activeTracks = MumboTrackKey.fixedTracks.map(\.rawKey).filter {
            !(pluginChainByTrack[$0] ?? []).isEmpty || $0 == key
        }
        guard !activeTracks.isEmpty else { return }
        recoveryStore.beginVerification(for: activeTracks)
        scheduleVerificationCompletion()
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

    // MARK: - Plugin Categories (Built-In Auto + Custom Overrides)

    public var availableCategories: [String] {
        categoryStore.allAvailableCategories()
    }

    public func category(for plugin: MumboDiscoveredPlugin) -> String {
        categoryStore.resolvedCategory(
            identifier: plugin.id,
            name: plugin.name,
            subtitle: plugin.subtitle,
            typeLabel: plugin.typeLabel
        )
    }

    public func category(for plugin: MumboTrackPlugin) -> String {
        categoryStore.resolvedCategory(
            identifier: plugin.identifier,
            name: plugin.name,
            subtitle: plugin.subtitle
        )
    }

    public func isCustomCategory(for identifier: String) -> Bool {
        categoryStore.isCustomOverride(for: identifier)
    }

    public func setCategoryOverride(_ category: String?, for identifier: String) {
        categoryStore.setOverride(category, for: identifier)
        savePluginCategories()
    }

    public func discoveredPlugins(in category: String?) -> [MumboDiscoveredPlugin] {
        guard let category = category?.trimmingCharacters(in: .whitespacesAndNewlines),
              !category.isEmpty else {
            return discoveredPlugins
        }
        return discoveredPlugins.filter {
            self.category(for: $0).localizedCaseInsensitiveCompare(category) == .orderedSame
        }
    }

    // MARK: - Variable Insert Slots (default 8, max 100)

    public func slotCount(for trackKey: String) -> Int {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let configured = slotCountByTrack[key] ?? MumboAudioRackConfig.defaultInsertSlots
        let existing = pluginChainByTrack[key]?.count ?? 0
        return MumboAudioRackConfig.clampSlotCount(max(configured, existing))
    }

    public func setSlotCount(_ count: Int, for trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let minRequired = max(1, pluginChainByTrack[key]?.count ?? 0)
        slotCountByTrack[key] = MumboAudioRackConfig.clampSlotCount(max(minRequired, count))
        saveSlotCounts()
    }

    // MARK: - Slot Management

    public func plugins(for trackKey: String) -> [MumboTrackPlugin] {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return pluginChainByTrack[key] ?? []
    }

    public func addPlugin(_ discovered: MumboDiscoveredPlugin, to trackKey: String) async {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let current = pluginChainByTrack[key] ?? []
        guard current.count < MumboAudioRackConfig.maxInsertSlots else {
            return
        }

        let plugin = MumboTrackPlugin(
            name: discovered.name,
            subtitle: discovered.subtitle,
            source: .audioUnit,
            identifier: discovered.id
        )
        pluginChainByTrack[key, default: []].append(plugin)
        if pluginChainByTrack[key, default: []].count > slotCount(for: key) {
            slotCountByTrack[key] = MumboAudioRackConfig.clampSlotCount(pluginChainByTrack[key]?.count ?? 1)
            saveSlotCounts()
        }
        saveChains()
        if !isSafeModeActive {
            beginVerificationIfNeeded(for: key)
            await instantiatePlugin(plugin, on: key)
        }
        syncTrack(key)
    }

    public func removePlugin(id: String, from trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        pluginChainByTrack[key]?.removeAll { $0.id == id }
        let removedUnit = loadedAudioUnits.removeValue(forKey: id)
        parameterStateByPlugin.removeValue(forKey: id)
        lastLoadErrorByPlugin.removeValue(forKey: id)
        autoBypassedPluginIDs.remove(id)
        saveChains()
        syncTrack(key)
        // Detach from the live DSP chain before deallocating render resources.
        removedUnit?.auAudioUnit.deallocateRenderResources()
    }

    public func movePlugin(in trackKey: String, from source: IndexSet, to destination: Int) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard var list = pluginChainByTrack[key] else { return }
        list.move(fromOffsets: source, toOffset: destination)
        pluginChainByTrack[key] = list
        saveChains()
        syncTrack(key)
    }

    public func movePlugin(id: String, on trackKey: String, direction: Int) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard var list = pluginChainByTrack[key],
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        let target = index + direction
        guard target >= 0, target < list.count else { return }
        list.swapAt(index, target)
        pluginChainByTrack[key] = list
        saveChains()
        syncTrack(key)
    }

    public func toggleBypass(pluginID: String, on trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard var list = pluginChainByTrack[key],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].bypassed.toggle()
        if !list[idx].bypassed {
            autoBypassedPluginIDs.remove(pluginID)
        }
        pluginChainByTrack[key] = list
        saveChains()
        syncTrack(key)
    }

    public func setStageGain(_ gain: Float, for pluginID: String, on trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard var list = pluginChainByTrack[key],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].stageGain = MumboAudioRackConfig.sanitizeGain(gain)
        pluginChainByTrack[key] = list
        saveChains()
        syncTrack(key)
    }

    public func setMix(_ mix: Float, for pluginID: String, on trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard var list = pluginChainByTrack[key],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].mix = MumboAudioRackConfig.sanitizeMix(mix)
        pluginChainByTrack[key] = list
        saveChains()
        syncTrack(key)
    }

    public func handleAutoBypass(trackKey: String, pluginID: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        autoBypassedPluginIDs.insert(pluginID)
        guard var list = pluginChainByTrack[key],
              let idx = list.firstIndex(where: { $0.id == pluginID }) else { return }
        list[idx].bypassed = true
        pluginChainByTrack[key] = list
        saveChains()
    }

    // MARK: - Track Sends (DFS Cycle-Safe)

    public func outgoingSends(from trackKey: String) -> [TrackSendRoute] {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return sendRoutes.filter { $0.sourceKey == key }
    }

    public func incomingSends(to trackKey: String) -> [TrackSendRoute] {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return sendRoutes.filter { $0.destinationKey == key }
    }

    /// Evaluates incoming `.sidechain` routes targeting `trackKey`, surfacing placeholder statuses
    /// for unavailable or unsupported sources (e.g., `remote:<identity>` in post-mix Option B mode).
    public func incomingSidechainStatuses(
        for trackKey: String,
        availableRemoteIdentities: Set<String> = [],
        supportsRemotePreMix: Bool = false
    ) -> [MumboSidechainSourceStatus] {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        return MumboTrackSendRouter.effectiveSidechainSends(for: key, routes: sendRoutes).map {
            MumboTrackSendRouter.sidechainSourceStatus(
                for: $0,
                availableRemoteIdentities: availableRemoteIdentities,
                supportsRemotePreMix: supportsRemotePreMix
            )
        }
    }

    /// Updates and persists built-in pre-fader `input -> masterBus1/2` sidechain ducking settings.
    public func updateSidechainDuckingConfig(_ config: MumboSidechainDuckingConfig) {
        let sanitized = config.sanitized
        sidechainDuckingConfig = sanitized
        saveDuckingConfig()
        if !isSafeModeActive {
            onSyncSidechainDucking?(sanitized)
        }
    }

    @discardableResult
    public func addSendRoute(
        sourceKey: String,
        destinationKey: String,
        mode: TrackSendMode = .audio,
        gain: Float = 1.0
    ) -> Result<TrackSendRoute, MumboTrackSendRouter.SendValidationError> {
        let candidate = TrackSendRoute(
            sourceKey: sourceKey,
            destinationKey: destinationKey,
            mode: mode,
            gain: gain
        )
        switch MumboTrackSendRouter.validateRoute(candidate, existingRoutes: sendRoutes) {
        case let .success(valid):
            sendRoutes.removeAll { $0.sourceKey == valid.sourceKey && $0.destinationKey == valid.destinationKey }
            sendRoutes.append(valid)
            lastSendError = nil
            saveSendRoutes()
            if !isSafeModeActive {
                onSyncSendRoutes?(sendRoutes)
            }
            return .success(valid)
        case let .failure(error):
            lastSendError = error.message
            return .failure(error)
        }
    }

    public func removeSendRoute(id: String) {
        sendRoutes.removeAll { $0.id == id }
        lastSendError = nil
        saveSendRoutes()
        if !isSafeModeActive {
            onSyncSendRoutes?(sendRoutes)
        }
    }

    public func removeSendRoute(sourceKey: String, destinationKey: String) {
        let src = MumboTrackKey.migrateRawKey(sourceKey)
        let dst = MumboTrackKey.migrateRawKey(destinationKey)
        sendRoutes.removeAll { $0.sourceKey == src && $0.destinationKey == dst }
        lastSendError = nil
        saveSendRoutes()
        if !isSafeModeActive {
            onSyncSendRoutes?(sendRoutes)
        }
    }

    public func updateSendRouteGain(_ gain: Float, id: String) {
        guard let idx = sendRoutes.firstIndex(where: { $0.id == id }) else { return }
        sendRoutes[idx].gain = MumboAudioRackConfig.sanitizeSendGain(gain)
        saveSendRoutes()
        if !isSafeModeActive {
            onSyncSendRoutes?(sendRoutes)
        }
    }

    // MARK: - Parameters

    public func setParameterValue(_ value: Float, address: UInt64, for pluginID: String, on trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard let unit = loadedAudioUnits[pluginID],
              let param = unit.auAudioUnit.parameterTree?.parameter(withAddress: address) else { return }
        param.value = value
        refreshParameters(for: pluginID)

        if var list = pluginChainByTrack[key],
           let idx = list.firstIndex(where: { $0.id == pluginID }) {
            list[idx].savedParameterValues[String(address)] = param.value
            pluginChainByTrack[key] = list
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

    // MARK: - Presets & One-Click Undo ("Restore Previous Chain")

    public func savePreset(name: String, from trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let chain = plugins(for: key)
        let unique = MumboAudioPluginChainPreset.uniqueName(name, existing: presets)
        let preset = MumboAudioPluginChainPreset(name: unique, slotCount: slotCount(for: key), plugins: chain)
        presets.append(preset)
        savePresets()
    }

    public func canRestorePreviousChain(for trackKey: String) -> Bool {
        undoHistory.canRestore(for: trackKey)
    }

    public func applyPreset(_ preset: MumboAudioPluginChainPreset, to trackKey: String) async {
        let key = MumboTrackKey.migrateRawKey(trackKey)

        // Capture exact previous chain snapshot BEFORE replacing so user can undo in one click.
        undoHistory.capture(trackKey: key, slotCount: slotCount(for: key), plugins: plugins(for: key))
        previousChainByTrack = undoHistory.snapshotsByTrack
        savePreviousChains()

        // Detach existing units from the live DSP chain before deallocating render resources.
        let removedUnits = detachUnits(for: key)
        let fresh = preset.makePlugins()
        pluginChainByTrack[key] = fresh
        slotCountByTrack[key] = MumboAudioRackConfig.clampSlotCount(max(preset.slotCount, fresh.count))
        saveChains()
        saveSlotCounts()
        syncTrack(key)

        for unit in removedUnits {
            unit.auAudioUnit.deallocateRenderResources()
        }

        if !isSafeModeActive {
            if !fresh.isEmpty {
                beginVerificationIfNeeded(for: key)
            }
            for plugin in fresh where plugin.autoLoad && !plugin.bypassed {
                await instantiatePlugin(plugin, on: key)
            }
        }
        syncTrack(key)
    }

    @discardableResult
    public func restorePreviousChain(for trackKey: String) async -> Bool {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard let snapshot = undoHistory.pop(for: key) else {
            return false
        }
        previousChainByTrack = undoHistory.snapshotsByTrack
        savePreviousChains()

        let removedUnits = detachUnits(for: key)
        pluginChainByTrack[key] = snapshot.plugins
        slotCountByTrack[key] = MumboAudioRackConfig.clampSlotCount(max(snapshot.slotCount, snapshot.plugins.count))
        saveChains()
        saveSlotCounts()
        syncTrack(key)

        for unit in removedUnits {
            unit.auAudioUnit.deallocateRenderResources()
        }

        if !isSafeModeActive {
            if !snapshot.plugins.isEmpty {
                beginVerificationIfNeeded(for: key)
            }
            for plugin in snapshot.plugins where plugin.autoLoad && !plugin.bypassed {
                await instantiatePlugin(plugin, on: key)
            }
        }
        syncTrack(key)
        return true
    }

    public func deletePreset(id: String) {
        presets.removeAll { $0.id == id }
        savePresets()
    }

    public func exportPresetJSON(_ preset: MumboAudioPluginChainPreset, from trackKey: String) throws -> Data {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        let title = MumboTrackKey(rawKey: key)?.displayTitle ?? key
        let file = preset.makeFile(sourceTrackKey: key, sourceTrackTitle: title)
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

    private func detachUnits(for trackKey: String) -> [AVAudioUnit] {
        var removedUnits: [AVAudioUnit] = []
        for old in plugins(for: trackKey) {
            if let unit = loadedAudioUnits.removeValue(forKey: old.id) {
                removedUnits.append(unit)
            }
            parameterStateByPlugin.removeValue(forKey: old.id)
            lastLoadErrorByPlugin.removeValue(forKey: old.id)
            autoBypassedPluginIDs.remove(old.id)
        }
        return removedUnits
    }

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
        for track in MumboTrackKey.fixedTracks {
            syncTrack(track.rawKey)
        }
    }

    private func syncTrack(_ trackKey: String) {
        let key = MumboTrackKey.migrateRawKey(trackKey)
        guard !isSafeModeActive else {
            if let withMix = onSyncTrackAudioUnitsWithMix {
                withMix(key, [], [], [], [])
            } else {
                onSyncTrackAudioUnits?(key, [], [], [])
            }
            return
        }
        var units: [AVAudioUnit] = []
        var gains: [Float] = []
        var ids: [String] = []
        var mixes: [Float] = []
        for plugin in plugins(for: key) where !plugin.bypassed {
            if let unit = loadedAudioUnits[plugin.id] {
                units.append(unit)
                gains.append(plugin.stageGain)
                ids.append(plugin.id)
                mixes.append(plugin.mix)
            }
        }
        if let withMix = onSyncTrackAudioUnitsWithMix {
            withMix(key, units, gains, ids, mixes)
        } else {
            onSyncTrackAudioUnits?(key, units, gains, ids)
        }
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

    // MARK: - Persistence & Migration

    private func loadState() {
        if let data = userDefaults.data(forKey: Self.chainsKey),
           let decoded = try? decoder.decode([String: [MumboTrackPlugin]].self, from: data) {
            let migrated = MumboAudioRackConfigMigrator.migrateTrackChains(decoded)
            pluginChainByTrack = migrated
            if migrated != decoded {
                saveChains()
            }
        }
        if let data = userDefaults.data(forKey: Self.slotCountsKey),
           let decoded = try? decoder.decode([String: Int].self, from: data) {
            let migrated = MumboAudioRackConfigMigrator.migrateSlotCounts(decoded)
            slotCountByTrack = migrated
            if migrated != decoded {
                saveSlotCounts()
            }
        }
        if let data = userDefaults.data(forKey: Self.sendRoutesKey),
           let decoded = try? decoder.decode([TrackSendRoute].self, from: data) {
            let sanitized = MumboTrackSendRouter.sanitizedRoutes(decoded)
            sendRoutes = sanitized
            if sanitized != decoded {
                saveSendRoutes()
            }
        }
        if let data = userDefaults.data(forKey: Self.presetsKey),
           let decoded = try? decoder.decode([MumboAudioPluginChainPreset].self, from: data) {
            presets = decoded
        }
        if let data = userDefaults.data(forKey: Self.previousChainsKey),
           let decoded = try? decoder.decode([String: MumboTrackChainUndoSnapshot].self, from: data) {
            undoHistory = MumboTrackChainUndoHistory(snapshotsByTrack: decoded)
            previousChainByTrack = undoHistory.snapshotsByTrack
        }
        if let data = userDefaults.data(forKey: Self.pluginCategoriesKey),
           let decoded = try? decoder.decode(MumboPluginCategoryStore.self, from: data) {
            categoryStore = decoded
        }
        if let data = userDefaults.data(forKey: Self.duckingConfigKey),
           let decoded = try? decoder.decode(MumboSidechainDuckingConfig.self, from: data) {
            sidechainDuckingConfig = decoded.sanitized
        }
    }

    private func saveChains() {
        if let data = try? encoder.encode(pluginChainByTrack) {
            userDefaults.set(data, forKey: Self.chainsKey)
        }
    }

    private func saveSlotCounts() {
        if let data = try? encoder.encode(slotCountByTrack) {
            userDefaults.set(data, forKey: Self.slotCountsKey)
        }
    }

    private func saveSendRoutes() {
        if let data = try? encoder.encode(sendRoutes) {
            userDefaults.set(data, forKey: Self.sendRoutesKey)
        }
    }

    private func savePresets() {
        if let data = try? encoder.encode(presets) {
            userDefaults.set(data, forKey: Self.presetsKey)
        }
    }

    private func savePreviousChains() {
        if let data = try? encoder.encode(previousChainByTrack) {
            userDefaults.set(data, forKey: Self.previousChainsKey)
        }
    }

    private func savePluginCategories() {
        if let data = try? encoder.encode(categoryStore) {
            userDefaults.set(data, forKey: Self.pluginCategoriesKey)
        }
    }

    private func saveDuckingConfig() {
        if let data = try? encoder.encode(sidechainDuckingConfig) {
            userDefaults.set(data, forKey: Self.duckingConfigKey)
        }
    }
}
