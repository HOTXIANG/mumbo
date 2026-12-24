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
}
