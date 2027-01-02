import Foundation
import XCTest
@testable import MumboCore

private final class LocalAudioSessionDriver: MumboAudioSessionDriver, @unchecked Sendable {
    var actions: [String] = []
    var permissionStatus: MumboAudioPermissionStatus = .granted

    func startLocalMonitor() throws {
        actions.append("startLocalMonitor")
    }

    func stopLocalMonitor() {
        actions.append("stopLocalMonitor")
    }

    func enterActiveCallMode() throws {
        actions.append("enterActiveCall")
    }

    func leaveActiveCallMode() {
        actions.append("leaveActiveCall")
    }

    func deactivateToAmbient() {
        actions.append("deactivateToAmbient")
    }

    func currentPermissionStatus() -> MumboAudioPermissionStatus {
        permissionStatus
    }

    func requestMicrophonePermission() async -> Bool {
        permissionStatus == .granted
    }
}

@MainActor
final class UnifiedAudioPreferencesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.mumbo.unified-audio-prefs.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    func testSingleSourceOfTruthSyncForAllAudioPreferences() async {
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        prefs.transmitMode = .ptt
        prefs.showPTTButton = true
        prefs.vadLowerThreshold = 0.12
        prefs.vadUpperThreshold = 0.34
        prefs.vadSilenceHoldMs = 180
        prefs.inputMicGainPercent = 140
        prefs.prioritySpeakerDuckingEnabled = true
        prefs.prioritySpeakerDuckFactor = 0.35
        prefs.globalOutputVolume = 1.25
        prefs.sidetoneEnabled = true
        prefs.sidetoneVolumePercent = 65
        prefs.voiceProcessingEnabled = false
        prefs.audioBitrateBps = 256_000
        prefs.hiResAudioEnabled = true
        prefs.inputChannelMapping = MumboInputChannelMapping(mode: .stereoPair, monoChannel: 1, stereoLeftChannel: 1, stereoRightChannel: 2)

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs
        )

        // Initial values flow from MumboPreferencesStore into MumboSessionStore & transport.
        XCTAssertEqual(store.transmitMode, .ptt)
        XCTAssertTrue(store.showPTTButton)
        XCTAssertEqual(transport.lastTransmitMode, .ptt)
        XCTAssertEqual(transport.lastVADConfiguration.lowerThreshold, 0.12, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.upperThreshold, 0.34, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.holdDurationSeconds, 0.18, accuracy: 1e-6)
        XCTAssertEqual(transport.lastInputMicGain, 1.4, accuracy: 1e-5)
        XCTAssertTrue(transport.prioritySpeakerDuckingConfig.isEnabled)
        XCTAssertEqual(transport.prioritySpeakerDuckingConfig.duckFactor, 0.35, accuracy: 1e-6)
        XCTAssertEqual(transport.globalOutputVolume, 1.25, accuracy: 1e-6)
        XCTAssertEqual(transport.audioProcessingConfig.maxBitrateBps, 256_000)
        XCTAssertTrue(transport.audioProcessingConfig.stereo)
        XCTAssertFalse(transport.audioProcessingConfig.dtx)
        XCTAssertTrue(transport.audioProcessingConfig.red)
        XCTAssertTrue(transport.audioProcessingConfig.inBandFEC)
        XCTAssertFalse(transport.audioProcessingConfig.echoCancellation)
        XCTAssertFalse(transport.audioProcessingConfig.noiseSuppression)
        XCTAssertFalse(transport.audioProcessingConfig.autoGainControl)

        // Mutating preferences updates store and transport.
        prefs.showPTTButton = false
        prefs.transmitMode = .continuous
        prefs.vadLowerThreshold = 0.06
        prefs.vadUpperThreshold = 0.28
        prefs.vadSilenceHoldMs = 220
        prefs.prioritySpeakerDuckingEnabled = false
        prefs.prioritySpeakerDuckFactor = 0.5
        prefs.globalOutputVolume = 0.85
        prefs.audioBitrateBps = 900_000 // clamps to 510 kbps
        XCTAssertEqual(prefs.audioBitrateBps, 510_000)
        XCTAssertEqual(transport.audioProcessingConfig.maxBitrateBps, 510_000)
        prefs.audioBitrateBps = 1_000 // clamps to 12 kbps
        XCTAssertEqual(prefs.audioBitrateBps, 12_000)
        prefs.audioBitrateBps = 320_000
        prefs.hiResAudioEnabled = false
        XCTAssertEqual(transport.audioProcessingConfig.maxBitrateBps, 320_000)
        XCTAssertFalse(transport.audioProcessingConfig.stereo)
        XCTAssertTrue(transport.audioProcessingConfig.dtx)

        XCTAssertFalse(store.showPTTButton)
        XCTAssertEqual(store.transmitMode, .continuous)
        XCTAssertEqual(transport.lastTransmitMode, .continuous)
        XCTAssertEqual(transport.lastVADConfiguration.lowerThreshold, 0.06, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.upperThreshold, 0.28, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.holdDurationSeconds, 0.22, accuracy: 1e-6)
        XCTAssertFalse(transport.prioritySpeakerDuckingConfig.isEnabled)
        XCTAssertEqual(transport.prioritySpeakerDuckingConfig.duckFactor, 0.5, accuracy: 1e-6)
        XCTAssertEqual(transport.globalOutputVolume, 0.85, accuracy: 1e-6)

        // Mutating store mirrors back to the single MumboPreferencesStore source of truth.
        store.transmitMode = .ptt
        store.showPTTButton = true
        XCTAssertEqual(prefs.transmitMode, .ptt)
        XCTAssertTrue(prefs.showPTTButton)
        XCTAssertEqual(transport.lastTransmitMode, .ptt)

        // Persistence round-trip.
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.transmitMode, .ptt)
        XCTAssertTrue(reloaded.showPTTButton)
        XCTAssertEqual(reloaded.vadLowerThreshold, 0.06, accuracy: 1e-6)
        XCTAssertEqual(reloaded.vadUpperThreshold, 0.28, accuracy: 1e-6)
        XCTAssertEqual(reloaded.vadSilenceHoldMs, 220)
        XCTAssertEqual(reloaded.inputMicGainPercent, 140, accuracy: 1e-6)
        XCTAssertFalse(reloaded.prioritySpeakerDuckingEnabled)
        XCTAssertEqual(reloaded.prioritySpeakerDuckFactor, 0.5, accuracy: 1e-6)
        XCTAssertEqual(reloaded.globalOutputVolume, 0.85, accuracy: 1e-6)
        XCTAssertTrue(reloaded.sidetoneEnabled)
        XCTAssertEqual(reloaded.sidetoneVolumePercent, 65, accuracy: 1e-6)
        XCTAssertFalse(reloaded.voiceProcessingEnabled)
        XCTAssertEqual(reloaded.audioBitrateBps, 320_000)
        XCTAssertFalse(reloaded.hiResAudioEnabled)
        XCTAssertEqual(reloaded.inputChannelMapping.mode, .stereoPair)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoLeftChannel, 1)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoRightChannel, 2)

        // Device selection routes cleanly through MumboSessionStore.
        await store.selectInputDevice(id: "mic-studio")
        await store.selectOutputDevice(id: "out-phones")
        XCTAssertEqual(store.selectedInputDeviceID, "mic-studio")
        XCTAssertEqual(store.selectedOutputDeviceID, "out-phones")
    }

    func testBindPreferencesRebindsAndDetachesPreviousStore() {
        let transport = MockVoiceTransport()
        let prefsA = MumboPreferencesStore(userDefaults: defaults)
        prefsA.transmitMode = .vad
        prefsA.showPTTButton = false
        prefsA.prioritySpeakerDuckFactor = 0.25

        let otherSuite = "com.mumbo.unified-audio-prefs-b.\(UUID().uuidString)"
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }

        let prefsB = MumboPreferencesStore(userDefaults: otherDefaults)
        prefsB.transmitMode = .ptt
        prefsB.showPTTButton = true
        prefsB.vadLowerThreshold = 0.14
        prefsB.vadUpperThreshold = 0.42
        prefsB.vadSilenceHoldMs = 150
        prefsB.prioritySpeakerDuckingEnabled = true
        prefsB.prioritySpeakerDuckFactor = 0.6

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefsA
        )
        XCTAssertEqual(store.transmitMode, .vad)
        XCTAssertFalse(store.showPTTButton)

        store.bindPreferences(prefsB)
        XCTAssertTrue(store.preferences === prefsB)
        XCTAssertEqual(store.transmitMode, .ptt)
        XCTAssertTrue(store.showPTTButton)
        XCTAssertEqual(transport.lastTransmitMode, .ptt)
        XCTAssertEqual(transport.lastVADConfiguration.lowerThreshold, 0.14, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.upperThreshold, 0.42, accuracy: 1e-6)
        XCTAssertEqual(transport.lastVADConfiguration.holdDurationSeconds, 0.15, accuracy: 1e-6)
        XCTAssertEqual(transport.prioritySpeakerDuckingConfig.duckFactor, 0.6, accuracy: 1e-6)

        // Old store is detached.
        prefsA.showPTTButton = false
        prefsA.transmitMode = .continuous
        XCTAssertTrue(store.showPTTButton)
        XCTAssertEqual(store.transmitMode, .ptt)

        // New store drives store and transport.
        prefsB.showPTTButton = false
        XCTAssertFalse(store.showPTTButton)
    }

    func testPreferencesAudioTabLeaseHandoffAndReturn() throws {
        let driver = LocalAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: coordinator,
            userDefaults: defaults,
            preferences: prefs
        )

        // Opening Preferences Audio tab acquires .inputSettings.
        try store.acquireAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        // Launching VAD Tutorial from Audio tab preserves monitor across handoff.
        let token = store.beginVADOnboardingHandoff(timeoutSeconds: 5.0)
        store.releaseAudioLease(.inputSettings)
        try store.enterVADOnboarding(preserveToken: token)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        // Returning to Audio tab re-acquires .inputSettings cleanly.
        store.exitVADOnboarding()
        try store.acquireAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        // Switching away from Audio tab releases .inputSettings back to ambient.
        store.releaseAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
    }

    func testDownlinkAudioModeAndManualSplitsPersistAcrossPreferencesReloads() {
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(prefs.downlinkAudioMode, .mixed)

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs
        )
        store.setDownlinkAudioMode(.direct)
        XCTAssertEqual(prefs.downlinkAudioMode, .direct)

        store.setDownlinkAudioMode(.mixed)
        XCTAssertEqual(prefs.downlinkAudioMode, .mixed)

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.downlinkAudioMode, .mixed)
    }
}
