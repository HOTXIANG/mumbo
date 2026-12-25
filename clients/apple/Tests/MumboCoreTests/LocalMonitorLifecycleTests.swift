import Foundation
import XCTest
@testable import MumboCore

private final class StubLocalMonitorDriver: MumboAudioSessionDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var _actions: [String] = []
    private var _permission: MumboAudioPermissionStatus
    private var _requestResult: Bool
    private var _requestCalls = 0

    init(
        permission: MumboAudioPermissionStatus = .granted,
        requestResult: Bool = true
    ) {
        self._permission = permission
        self._requestResult = requestResult
    }

    var actions: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _actions
    }

    var requestCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCalls
    }

    var permission: MumboAudioPermissionStatus {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _permission
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _permission = newValue
        }
    }

    var requestResult: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _requestResult
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _requestResult = newValue
        }
    }

    func startLocalMonitor() throws {
        lock.lock()
        _actions.append("startLocalMonitor")
        lock.unlock()
    }

    func stopLocalMonitor() {
        lock.lock()
        _actions.append("stopLocalMonitor")
        lock.unlock()
    }

    func enterActiveCallMode() throws {
        lock.lock()
        _actions.append("enterActiveCallMode")
        lock.unlock()
    }

    func leaveActiveCallMode() {
        lock.lock()
        _actions.append("leaveActiveCallMode")
        lock.unlock()
    }

    func deactivateToAmbient() {
        lock.lock()
        _actions.append("deactivateToAmbient")
        lock.unlock()
    }

    func currentPermissionStatus() -> MumboAudioPermissionStatus {
        permission
    }

    private func recordPermissionRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _requestCalls += 1
        let result = _requestResult
        _permission = result ? .granted : .denied
        return result
    }

    func requestMicrophonePermission() async -> Bool {
        recordPermissionRequest()
    }
}

final class LocalMonitorLifecycleTests: XCTestCase {
    @MainActor
    func testColdStoreStartsIdleAndNeverActivatesMic() {
        let driver = StubLocalMonitorDriver(permission: .granted)
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: coordinator
        )

        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertTrue(coordinator.activeLeases.isEmpty)
        XCTAssertTrue(driver.actions.isEmpty)
        XCTAssertEqual(store.microphonePermissionStatus, .granted)
        XCTAssertEqual(transport.connectionState, .disconnected)
    }

    @MainActor
    func testLocalMonitorLeaseAcquireHandoffAndSerialActiveCallTransfer() throws {
        let driver = StubLocalMonitorDriver(permission: .granted)
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: coordinator
        )

        // 1. Preferences Audio tab acquires .inputSettings -> starts local monitor (zero uplink).
        try store.acquireAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])
        XCTAssertEqual(transport.connectionState, .disconnected)

        // 2. Opening VAD tutorial from Preferences hands off via 5s preserve token without glitching.
        let token = store.beginVADOnboardingHandoff(timeoutSeconds: 5.0)
        store.releaseAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        try store.enterVADOnboarding(preserveToken: token)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        // 3. Joining a voice channel transfers ownership serially: stopLocalMonitor -> enterActiveCallMode.
        try store.acquireAudioLease(.activeCall)
        XCTAssertEqual(coordinator.currentMode, .activeVoiceCall)
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "enterActiveCallMode"])

        // 4. Leaving active call while Audio Mixer lease is still active returns to .localMonitor.
        try store.acquireAudioLease(.audioMixer)
        store.releaseAudioLease(.activeCall)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(
            driver.actions,
            [
                "startLocalMonitor",
                "stopLocalMonitor",
                "enterActiveCallMode",
                "leaveActiveCallMode",
                "startLocalMonitor"
            ]
        )

        // 5. Closing VAD tutorial and Audio Mixer stops mic cleanly and deactivates to ambient.
        store.exitVADOnboarding()
        XCTAssertEqual(coordinator.currentMode, .localMonitor) // .audioMixer still held
        store.releaseAudioLease(.audioMixer)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertEqual(
            driver.actions.suffix(2),
            ["stopLocalMonitor", "deactivateToAmbient"]
        )
    }

    @MainActor
    func testPermissionUndeterminedRequestsAndHandlesGrantAndDenial() async throws {
        // Case A: undetermined -> user grants permission
        let grantDriver = StubLocalMonitorDriver(permission: .undetermined, requestResult: true)
        let grantCoord = MumboAudioSessionCoordinator(driver: grantDriver)
        let grantStore = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            audioSessionCoordinator: grantCoord
        )

        try await grantStore.enterVADOnboardingWithPermissionCheck()
        XCTAssertEqual(grantDriver.requestCalls, 1)
        XCTAssertEqual(grantCoord.currentMode, .localMonitor)
        XCTAssertEqual(grantDriver.actions, ["startLocalMonitor"])
        grantStore.exitVADOnboarding()
        XCTAssertEqual(grantCoord.currentMode, .idleAmbient)

        // Case B: undetermined -> user denies permission
        let denyDriver = StubLocalMonitorDriver(permission: .undetermined, requestResult: false)
        let denyCoord = MumboAudioSessionCoordinator(driver: denyDriver)
        let denyStore = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            audioSessionCoordinator: denyCoord
        )

        do {
            try await denyStore.acquireAudioLeaseWithPermissionCheck(.audioMixer)
            XCTFail("Expected microphonePermissionDenied")
        } catch let error as MumboAudioSessionError {
            XCTAssertEqual(error, .microphonePermissionDenied)
        }
        XCTAssertEqual(denyDriver.requestCalls, 1)
        XCTAssertEqual(denyCoord.currentMode, .idleAmbient)
        XCTAssertTrue(denyDriver.actions.isEmpty)

        // Case C: restricted -> fast fail without prompting
        let restrictedDriver = StubLocalMonitorDriver(permission: .restricted)
        let restrictedCoord = MumboAudioSessionCoordinator(driver: restrictedDriver)
        let restrictedStore = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            audioSessionCoordinator: restrictedCoord
        )

        do {
            try await restrictedStore.acquireAudioLeaseWithPermissionCheck(.inputSettings)
            XCTFail("Expected microphonePermissionRestricted")
        } catch let error as MumboAudioSessionError {
            XCTAssertEqual(error, .microphonePermissionRestricted)
        }
        XCTAssertEqual(restrictedDriver.requestCalls, 0)
        XCTAssertEqual(restrictedCoord.currentMode, .idleAmbient)
    }

    @MainActor
    func testLocalMonitorPreservesLiveCalibrationLevelEvenWhenPTTMutedWithZeroUplink() async throws {
        let suiteName = "com.mumbo.local-monitor-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let driver = StubLocalMonitorDriver(permission: .granted)
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: coordinator,
            userDefaults: defaults
        )

        // Switching to PTT + muted transport keeps localAudioLevel suppressed at 0 when idle.
        store.transmitMode = .ptt
        try await transport.setMuted(true)
        transport.localAudioLevel = 0.42
        transport.onStateChange?()
        XCTAssertTrue(store.isMuted)
        XCTAssertEqual(store.localAudioLevel, 0.0)

        // Once .localMonitor lease is active (VAD onboarding / Audio settings / Audio Mixer),
        // calibration bar shows live local input with zero network uplink.
        try store.acquireAudioLease(.audioMixer)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(transport.connectionState, .disconnected)
        transport.onStateChange?()
        XCTAssertEqual(store.localAudioLevel, 0.42, accuracy: 0.001)
        XCTAssertNil(store.activeChannelID)

        // Releasing .localMonitor suppresses level back to 0 while transport remains muted.
        store.releaseAudioLease(.audioMixer)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        transport.onStateChange?()
        XCTAssertEqual(store.localAudioLevel, 0.0)
    }

    func testComputeMappedLevelsRespectsChannelMappingGainLimiterAndSanitizesNaN() {
        let frames = 4
        var ch0: [Float] = [0.5, -0.5, Float.nan, 0.5]
        var ch1: [Float] = [0.1, 0.1, Float.infinity, -0.1]

        ch0.withUnsafeMutableBufferPointer { b0 in
            ch1.withUnsafeMutableBufferPointer { b1 in
                var ptrs: [UnsafeMutablePointer<Float>] = [b0.baseAddress!, b1.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { table in
                    // Mono channel 1 (index 0) at 100% gain: NaN sanitized to 0, rms = sqrt(0.75/4), peak = 0.5.
                    let mono1 = MumboAudioDSPHelpers.computeMappedLevels(
                        channels: table.baseAddress!,
                        channelCount: 2,
                        frameCount: frames,
                        mapping: MumboInputChannelMapping(mode: .mono, monoChannel: 1),
                        gain: 1.0
                    )
                    XCTAssertEqual(mono1.peak, 0.5, accuracy: 0.0001)
                    XCTAssertEqual(mono1.rms, sqrt(Float(0.75 / 4.0)), accuracy: 0.0001)

                    // Mono channel 2 (index 1) at 100% gain: Inf sanitized to 0, peak = 0.1.
                    let mono2 = MumboAudioDSPHelpers.computeMappedLevels(
                        channels: table.baseAddress!,
                        channelCount: 2,
                        frameCount: frames,
                        mapping: MumboInputChannelMapping(mode: .mono, monoChannel: 2),
                        gain: 1.0
                    )
                    XCTAssertEqual(mono2.peak, 0.1, accuracy: 0.0001)

                    // Stereo mix at 200% gain engages soft-knee limiter (stays <= 1.0).
                    let boosted = MumboAudioDSPHelpers.computeMappedLevels(
                        channels: table.baseAddress!,
                        channelCount: 2,
                        frameCount: frames,
                        mapping: MumboInputChannelMapping(mode: .stereoMix),
                        gain: 2.0
                    )
                    XCTAssertLessThanOrEqual(boosted.peak, 1.0)
                    XCTAssertGreaterThan(boosted.peak, 0.9)
                    XCTAssertTrue(boosted.rms.isFinite)

                    // Stereo pair with out-of-range channel index clamps cleanly without OOB.
                    let clamped = MumboAudioDSPHelpers.computeMappedLevels(
                        channels: table.baseAddress!,
                        channelCount: 2,
                        frameCount: frames,
                        mapping: MumboInputChannelMapping(mode: .stereoPair, stereoLeftChannel: 9, stereoRightChannel: 10),
                        gain: 1.0
                    )
                    XCTAssertEqual(clamped.peak, 0.1, accuracy: 0.0001)
                }
            }
        }
    }
}
