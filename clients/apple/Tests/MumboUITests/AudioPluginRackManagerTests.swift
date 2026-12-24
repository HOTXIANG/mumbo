import Foundation
import MumboCore
@testable import MumboUI
import XCTest

@MainActor
final class AudioPluginRackManagerTests: XCTestCase {
    private var suiteName: String!
    private var testDefaults: UserDefaults!
    private var recoveryStore: MumboSafeModeRecoveryStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.rackManager.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
        testDefaults.removePersistentDomain(forName: suiteName)
        recoveryStore = MumboSafeModeRecoveryStore(
            userDefaults: testDefaults,
            pendingKey: "test.rack.pending",
            lifecycleKey: "test.rack.lifecycle"
        )
    }

    override func tearDown() {
        testDefaults.removePersistentDomain(forName: suiteName)
        recoveryStore = nil
        testDefaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testLegacyMasterBusMigrationOnLoad() throws {
        let legacyPlugin = MumboTrackPlugin(
            id: "legacy-1",
            name: "Legacy Limiter",
            subtitle: "Vendor · Effect",
            identifier: "au:1:2:3",
            stageGain: 0.85,
            mix: 0.7
        )
        let chainsData = try JSONEncoder().encode(["masterBus": [legacyPlugin]])
        testDefaults.set(chainsData, forKey: "mumbo.audioRack.chains.v1")
        let slotData = try JSONEncoder().encode(["masterBus": 12])
        testDefaults.set(slotData, forKey: "mumbo.audioRack.slotCounts.v1")

        let manager = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        XCTAssertTrue(manager.pluginChainByTrack["masterBus"] == nil)
        XCTAssertEqual(manager.plugins(for: "masterBus1").map(\.id), ["legacy-1"])
        XCTAssertEqual(manager.plugins(for: "masterBus").map(\.id), ["legacy-1"])
        XCTAssertEqual(manager.slotCount(for: "masterBus1"), 12)
    }

    func testSafeModeSkipsPluginLoadingAndPreservesConfig() async throws {
        let crashingPlugin = MumboTrackPlugin(
            id: "crash-1",
            name: "Crashing AU",
            subtitle: "Vendor · Effect",
            identifier: "au:999:999:999",
            bypassed: false
        )
        let chainsData = try JSONEncoder().encode(["input": [crashingPlugin]])
        testDefaults.set(chainsData, forKey: "mumbo.audioRack.chains.v1")
        recoveryStore.beginVerification(for: ["input"])

        let manager = AudioPluginRackManager(
            userDefaults: testDefaults,
            recoveryStore: recoveryStore,
            verificationDelay: .milliseconds(50)
        )
        var syncedCounts: [String: Int] = [:]
        var syncedRouteCount: Int?
        manager.onSyncTrackAudioUnitsWithMix = { key, units, _, _, _ in
            syncedCounts[key] = units.count
        }
        manager.onSyncSendRoutes = { routes in
            syncedRouteCount = routes.count
        }

        XCTAssertTrue(manager.startupRecoveryContext().shouldOfferSafeMode)
        await manager.initializeOnStartup(useSafeMode: true)

        XCTAssertTrue(manager.isSafeModeActive)
        // Configuration is preserved so the user can inspect/remove the offending plugin.
        XCTAssertEqual(manager.plugins(for: "input").map(\.id), ["crash-1"])
        // Runtime chains and routes are cleared; NO AudioUnit instantiation attempted.
        XCTAssertTrue(manager.loadedAudioUnits.isEmpty)
        XCTAssertTrue(manager.lastLoadErrorByPlugin.isEmpty)
        XCTAssertEqual(syncedCounts["input"], 0)
        XCTAssertEqual(syncedCounts["sidetone"], 0)
        XCTAssertEqual(syncedCounts["masterBus1"], 0)
        XCTAssertEqual(syncedCounts["masterBus2"], 0)
        XCTAssertEqual(syncedRouteCount, 0)
        XCTAssertFalse(manager.startupRecoveryContext().shouldOfferSafeMode)
    }

    func testApplyPresetAndRestorePreviousChainUndo() async throws {
        let orig = MumboTrackPlugin(
            id: "orig-1",
            name: "Original EQ",
            subtitle: "Apple · Effect",
            identifier: "au:1:2:3",
            bypassed: false,
            stageGain: 0.75,
            mix: 0.45,
            savedParameterValues: ["42": 0.25]
        )
        let chainsData = try JSONEncoder().encode(["input": [orig]])
        testDefaults.set(chainsData, forKey: "mumbo.audioRack.chains.v1")

        let manager = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        manager.setSlotCount(16, for: "input")
        await manager.initializeOnStartup(useSafeMode: true)

        let replacement = MumboTrackPlugin(
            id: "preset-p1",
            name: "Preset Comp",
            subtitle: "Apple · Effect",
            identifier: "au:4:5:6",
            stageGain: 1.5,
            mix: 0.9
        )
        let preset = MumboAudioPluginChainPreset(name: "Broadcast", slotCount: 6, plugins: [replacement])

        await manager.applyPreset(preset, to: "input")
        XCTAssertTrue(manager.canRestorePreviousChain(for: "input"))
        XCTAssertEqual(manager.plugins(for: "input").map(\.name), ["Preset Comp"])
        XCTAssertEqual(manager.slotCount(for: "input"), 6)

        let restored = await manager.restorePreviousChain(for: "input")
        XCTAssertTrue(restored)
        XCTAssertFalse(manager.canRestorePreviousChain(for: "input"))
        XCTAssertEqual(manager.slotCount(for: "input"), 16)
        let current = manager.plugins(for: "input")
        XCTAssertEqual(current.count, 1)
        XCTAssertEqual(current[0].id, "orig-1")
        XCTAssertEqual(current[0].stageGain, 0.75, accuracy: 0.001)
        XCTAssertEqual(current[0].mix, 0.45, accuracy: 0.001)
        XCTAssertEqual(current[0].savedParameterValues["42"], 0.25)
    }

    func testSendRouteManagementAndSlotLimit() async {
        let manager = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        XCTAssertEqual(manager.slotCount(for: "input"), 8)
        manager.setSlotCount(500, for: "input")
        XCTAssertEqual(manager.slotCount(for: "input"), 100)

        // Valid input -> sidetone (.audio).
        let ok = manager.addSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .audio, gain: 0.7)
        if case .failure = ok { XCTFail("Expected valid input -> sidetone route") }
        XCTAssertEqual(manager.outgoingSends(from: "input").count, 1)

        // Reject masterBus1 -> input (cannot emit send).
        let invalid = manager.addSendRoute(sourceKey: "masterBus1", destinationKey: "input", mode: .audio)
        if case .success = invalid { XCTFail("Master bus must not emit sends") }
        XCTAssertNotNil(manager.lastSendError)

        // Reject sidetone sidechain.
        let badSidechain = manager.addSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .sidechain)
        if case .success = badSidechain { XCTFail("Sidetone must reject sidechain") }

        // Auto-bypass updates state.
        let p = MumboDiscoveredPlugin(id: "au:1:2:3", name: "Test", manufacturer: "M", typeLabel: "Effect", isSandboxSafe: true)
        await manager.initializeOnStartup(useSafeMode: true)
        await manager.addPlugin(p, to: "input")
        let addedID = manager.plugins(for: "input")[0].id
        manager.handleAutoBypass(trackKey: "input", pluginID: addedID)
        XCTAssertTrue(manager.autoBypassedPluginIDs.contains(addedID))
        XCTAssertTrue(manager.plugins(for: "input")[0].bypassed)
    }

    func testNormalVerificationTimerClearsSentinelAfterDelay() async throws {
        let plugin = MumboTrackPlugin(
            id: "v-1",
            name: "Invalid Placeholder",
            subtitle: "Test",
            identifier: "au:0:0:0",
            bypassed: true
        )
        let chainsData = try JSONEncoder().encode(["input": [plugin]])
        testDefaults.set(chainsData, forKey: "mumbo.audioRack.chains.v1")

        let manager = AudioPluginRackManager(
            userDefaults: testDefaults,
            recoveryStore: recoveryStore,
            verificationDelay: .milliseconds(80)
        )
        await manager.initializeOnStartup(useSafeMode: false)

        // Sentinel MUST still be armed right after startup before timer fires!
        XCTAssertTrue(manager.startupRecoveryContext().shouldOfferSafeMode)

        // Wait past verification delay -> sentinel cleared cleanly.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(manager.startupRecoveryContext().shouldOfferSafeMode)
    }

    func testCategoryOverridesPersistAndSidechainDuckingConfigAndStatuses() async throws {
        let manager = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        await manager.initializeOnStartup(useSafeMode: false)

        // Custom category override persists across reload.
        manager.setCategoryOverride("Broadcast Essentials", for: "au:10:20:30")
        XCTAssertTrue(manager.isCustomCategory(for: "au:10:20:30"))
        XCTAssertTrue(manager.availableCategories.contains("Broadcast Essentials"))

        let samplePlugin = MumboTrackPlugin(
            id: "cat-1",
            name: "UnknownTool",
            subtitle: "Vendor · Effect",
            identifier: "au:10:20:30"
        )
        XCTAssertEqual(manager.category(for: samplePlugin), "Broadcast Essentials")

        // Ducking config syncs and persists.
        var syncedDucking: MumboSidechainDuckingConfig?
        manager.onSyncSidechainDucking = { cfg in syncedDucking = cfg }
        let updatedDucking = MumboSidechainDuckingConfig(
            enabled: true,
            thresholdLinear: 0.08,
            ratio: 8.0,
            attackSeconds: 0.004,
            releaseSeconds: 0.200,
            sendGain: 1.2,
            maxReductionDB: 18.0
        )
        manager.updateSidechainDuckingConfig(updatedDucking)
        XCTAssertEqual(syncedDucking, updatedDucking)

        // Unavailable remote sidechain route preserved and reported as placeholder.
        _ = manager.addSendRoute(sourceKey: "remote:bob", destinationKey: "masterBus1", mode: .sidechain)
        _ = manager.addSendRoute(sourceKey: "input", destinationKey: "masterBus1", mode: .sidechain)
        let statuses = manager.incomingSidechainStatuses(for: "masterBus1")
        XCTAssertEqual(statuses.count, 2)
        let remoteStatus = statuses.first { $0.route.sourceKey == "remote:bob" }
        let inputStatus = statuses.first { $0.route.sourceKey == "input" }
        XCTAssertEqual(remoteStatus?.isAvailable, false)
        XCTAssertNotNil(remoteStatus?.placeholderReason)
        XCTAssertEqual(inputStatus?.isAvailable, true)

        // Reload verifies persistence of overrides and ducking config.
        let reloaded = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        XCTAssertEqual(reloaded.category(for: samplePlugin), "Broadcast Essentials")
        XCTAssertEqual(reloaded.sidechainDuckingConfig, updatedDucking)

        // Reset override falls back to auto.
        reloaded.setCategoryOverride(nil, for: "au:10:20:30")
        XCTAssertFalse(reloaded.isCustomCategory(for: "au:10:20:30"))
        XCTAssertEqual(reloaded.category(for: samplePlugin), "Other")
    }

    func testPresetJSONExportImportRoundTripPreservesV2Schema() throws {
        let manager = AudioPluginRackManager(userDefaults: testDefaults, recoveryStore: recoveryStore)
        let plugin = MumboTrackPlugin(
            id: "exp-1",
            name: "AUNBandEQ",
            subtitle: "Apple · Effect",
            identifier: "au:1:2:3",
            bypassed: false,
            stageGain: 0.9,
            mix: 0.65,
            savedParameterValues: ["10": 3.5]
        )
        let preset = MumboAudioPluginChainPreset(name: "Radio Voice", slotCount: 12, plugins: [plugin])
        let data = try manager.exportPresetJSON(preset, from: "masterBus")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(MumboTrackChainPresetFile.self, from: data)
        XCTAssertEqual(file.version, 2)
        XCTAssertEqual(file.sourceTrackKey, "masterBus1")
        XCTAssertEqual(file.slotCount, 12)
        XCTAssertEqual(file.plugins.count, 1)
        XCTAssertEqual(file.plugins[0].mix, 0.65, accuracy: 0.0001)

        let imported1 = try manager.importPresetJSON(data)
        let imported2 = try manager.importPresetJSON(data)
        XCTAssertEqual(imported1.name, "Radio Voice")
        XCTAssertEqual(imported2.name, "Radio Voice 2")
        XCTAssertEqual(manager.presets.count, 2)
        XCTAssertNotEqual(imported1.plugins[0].id, imported2.plugins[0].id)
    }
}
