import Foundation
import XCTest
@testable import MumboCore

private final class RecordingAudioSessionDriver: MumboAudioSessionDriver, @unchecked Sendable {
    var actions: [String] = []
    var permissionStatus: MumboAudioPermissionStatus = .granted
    var requestResult: Bool = false
    var requestCount: Int = 0
    var failNextStartLocalMonitor = false
    var failNextEnterActiveCall = false

    func startLocalMonitor() throws {
        if failNextStartLocalMonitor {
            failNextStartLocalMonitor = false
            throw MumboAudioSessionError.driverFailure("simulated hardware failure")
        }
        actions.append("startLocalMonitor")
    }

    func stopLocalMonitor() {
        actions.append("stopLocalMonitor")
    }

    func enterActiveCallMode() throws {
        if failNextEnterActiveCall {
            failNextEnterActiveCall = false
            throw MumboAudioSessionError.driverFailure("simulated active call failure")
        }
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
        requestCount += 1
        return requestResult
    }
}

final class AudioLifecycleControllerTests: XCTestCase {
    // MARK: - VAD In-Stream Clamping

    func testVADConfigurationClampedForInStreamGating() {
        let tight = MumboVADConfiguration(
            lowerThreshold: 0.50,
            upperThreshold: 0.51,
            holdDurationSeconds: 0.80,
            minAttackSamples: 2
        ).clampedForInStreamGating()
        XCTAssertEqual(tight.lowerThreshold, 0.50, accuracy: 1e-6)
        XCTAssertEqual(tight.upperThreshold, 0.55, accuracy: 1e-6)
        XCTAssertEqual(tight.holdDurationSeconds, 0.30, accuracy: 1e-9)

        let topEdge = MumboVADConfiguration(
            lowerThreshold: 0.98,
            upperThreshold: 1.0,
            holdDurationSeconds: -1.0,
            minAttackSamples: 0
        ).clampedForInStreamGating()
        XCTAssertEqual(topEdge.lowerThreshold, 0.95, accuracy: 1e-6)
        XCTAssertEqual(topEdge.upperThreshold, 1.0, accuracy: 1e-6)
        XCTAssertEqual(topEdge.holdDurationSeconds, 0.0, accuracy: 1e-9)
        XCTAssertEqual(topEdge.minAttackSamples, 1)

        let nonFinite = MumboVADConfiguration(
            lowerThreshold: .nan,
            upperThreshold: -.infinity,
            holdDurationSeconds: .infinity,
            minAttackSamples: 1
        ).clampedForInStreamGating()
        XCTAssertEqual(nonFinite.lowerThreshold, 0.0, accuracy: 1e-6)
        XCTAssertEqual(nonFinite.upperThreshold, 0.05, accuracy: 1e-6)
        XCTAssertEqual(nonFinite.holdDurationSeconds, 0.0, accuracy: 1e-9)
    }

    // MARK: - Lock-Free In-Stream Audio Gate

    private func withBuffer(
        channels: Int = 1,
        frames: Int = 480,
        fill value: Float = 0.0,
        _ body: (UnsafePointer<UnsafeMutablePointer<Float>>, [UnsafeMutablePointer<Float>]) -> Void
    ) {
        let ptrs: [UnsafeMutablePointer<Float>] = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: value, count: frames)
            return p
        }
        defer {
            for p in ptrs {
                p.deinitialize(count: frames)
                p.deallocate()
            }
        }
        ptrs.withUnsafeBufferPointer { buf in
            body(buf.baseAddress!, ptrs)
        }
    }

    func testInStreamAudioGateContinuousPTTAndSelfMute() {
        let gate = MumboInStreamAudioGate(mode: .continuous)

        withBuffer(channels: 2, frames: 256, fill: 0.4) { base, ptrs in
            let passed = gate.processInPlace(channels: base, channelCount: 2, frameCount: 256, sampleRateHz: 48_000)
            XCTAssertTrue(passed)
            XCTAssertEqual(ptrs[0][0], 0.4, accuracy: 1e-6)
            XCTAssertTrue(gate.meterSnapshot().isGateOpen)
            XCTAssertGreaterThan(gate.meterSnapshot().outputRMS, 0.39)
        }

        // Switch to PTT (closed by default; blanking window active briefly)
        gate.setMode(.ptt, blankingSeconds: 0.0)
        withBuffer(channels: 1, frames: 256, fill: 0.5) { base, ptrs in
            let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 256, sampleRateHz: 48_000)
            XCTAssertFalse(passed)
            XCTAssertEqual(ptrs[0][0], 0.0)
            XCTAssertEqual(ptrs[0][255], 0.0)
            let snap = gate.meterSnapshot()
            XCTAssertFalse(snap.isGateOpen)
            XCTAssertGreaterThan(snap.rawInputRMS, 0.49)
            XCTAssertEqual(snap.outputRMS, 0.0)
        }

        // Press PTT -> immediately passes audio without recreating track
        gate.setPTTActive(true)
        withBuffer(channels: 1, frames: 256, fill: 0.5) { base, ptrs in
            let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 256, sampleRateHz: 48_000)
            XCTAssertTrue(passed)
            XCTAssertEqual(ptrs[0][10], 0.5, accuracy: 1e-6)
        }

        // Explicit mute overrides PTT and zeroes both raw and output meters
        gate.setSelfMuted(true)
        withBuffer(channels: 1, frames: 256, fill: 0.6) { base, ptrs in
            let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 256, sampleRateHz: 48_000)
            XCTAssertFalse(passed)
            XCTAssertEqual(ptrs[0][0], 0.0)
            XCTAssertEqual(gate.meterSnapshot().rawInputRMS, 0.0)
            XCTAssertEqual(gate.meterSnapshot().outputRMS, 0.0)
        }
    }

    func testInStreamAudioGateVADHysteresisHoldAndInt16Scale() {
        // lower = 0.25 (-45 dBFS), upper = 0.50 (-30 dBFS)
        let config = MumboVADConfiguration(
            lowerThreshold: 0.25,
            upperThreshold: 0.50,
            holdDurationSeconds: 0.02, // 960 frames @ 48kHz
            minAttackSamples: 2
        )
        let gate = MumboInStreamAudioGate(mode: .vad, vadConfiguration: config, blankingSeconds: 0.0)
        let scale: Float = 1.0 / 32_768.0
        let subLower = powf(10.0, -50.0 / 20.0) * 32_768.0 // -50 dBFS (< -45 dBFS lower)

        // First loud frame (-6 dBFS -> 0.90 >= 0.50) -> attacking (still closed)
        withBuffer(frames: 480, fill: 16_384.0) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }

        // Second loud frame -> open
        withBuffer(frames: 480, fill: 16_384.0) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 16_384.0, accuracy: 1e-4)
        }

        // Drop below lower (-50 dBFS -> 0.167 < 0.25) -> first 480 frames remain open in hold
        withBuffer(frames: 480, fill: subLower) { base, _ in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
        }

        // Second 480 frames exhaust 960-frame hold -> closed & zeroed
        withBuffer(frames: 480, fill: subLower) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }
    }

    func testInStreamAudioGateMatchesDisplayMeterLevelOneToOne() {
        let lowerDB: Float = -42.0
        let upperDB: Float = -24.0
        let lowerNorm = MumboAudioDSPHelpers.dbfsToNormalized(lowerDB) // 0.30
        let upperNorm = MumboAudioDSPHelpers.dbfsToNormalized(upperDB) // 0.60
        let gate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: MumboVADConfiguration(
                lowerThreshold: lowerNorm,
                upperThreshold: upperNorm,
                holdDurationSeconds: 0.0,
                minAttackSamples: 1
            ),
            blankingSeconds: 0.0
        )

        func sendConstant(_ amplitude: Float) -> (opened: Bool, meter: Float) {
            var passed = false
            withBuffer(frames: 480, fill: amplitude) { base, _ in
                passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000)
            }
            let snap = gate.meterSnapshot()
            return (passed, MumboAudioDSPHelpers.displayMeterLevel(rms: snap.rawInputRMS, peak: snap.rawInputPeak))
        }

        // Just below upper (-25 dBFS): meter < upperNorm and gate stays closed.
        let belowUpper = sendConstant(powf(10.0, -25.0 / 20.0))
        XCTAssertLessThan(belowUpper.meter, upperNorm)
        XCTAssertFalse(belowUpper.opened)

        // Just above upper (-23 dBFS): meter >= upperNorm and gate opens immediately.
        let aboveUpper = sendConstant(powf(10.0, -23.0 / 20.0))
        XCTAssertGreaterThanOrEqual(aboveUpper.meter, upperNorm)
        XCTAssertTrue(aboveUpper.opened)

        // Hysteresis band (-30 dBFS): lowerNorm < meter < upperNorm, gate stays open.
        let inBand = sendConstant(powf(10.0, -30.0 / 20.0))
        XCTAssertGreaterThan(inBand.meter, lowerNorm)
        XCTAssertLessThan(inBand.meter, upperNorm)
        XCTAssertTrue(inBand.opened)

        // Just below lower (-43 dBFS): meter <= lowerNorm, gate closes (0 ms hold).
        let belowLower = sendConstant(powf(10.0, -43.0 / 20.0))
        XCTAssertLessThanOrEqual(belowLower.meter, lowerNorm)
        XCTAssertFalse(belowLower.opened)
    }

    func testInStreamAudioGateModeSwitchBlankingWindow() {
        let gate = MumboInStreamAudioGate(mode: .continuous, blankingSeconds: 0.02) // 960 frames @ 48kHz
        withBuffer(frames: 480, fill: 0.5) { base, _ in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
        }

        // Switch mode to continuous -> wait, switch to ptt with active=true? First switch to vad, blanking zeroes 960 frames.
        gate.setMode(.vad, blankingSeconds: 0.02)
        withBuffer(frames: 480, fill: 0.9) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }
        withBuffer(frames: 480, fill: 0.9) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }
        // After blanking ends, VAD begins fresh attack
        gate.updateVADConfiguration(MumboVADConfiguration(lowerThreshold: 0.1, upperThreshold: 0.2, holdDurationSeconds: 0.1, minAttackSamples: 1))
        withBuffer(frames: 480, fill: 0.9) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.9, accuracy: 1e-6)
        }
    }

    func testInStreamAudioGateSanitizesNaNInfinityAndEmptyBuffers() {
        let gate = MumboInStreamAudioGate(mode: .continuous, blankingSeconds: 0.0)

        withBuffer(frames: 6, fill: 0.25) { base, ptrs in
            ptrs[0][0] = .nan
            ptrs[0][1] = .infinity
            ptrs[0][2] = -.infinity
            ptrs[0][3] = 0.5
            ptrs[0][4] = -0.5
            ptrs[0][5] = 0.25

            let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 6, sampleRateHz: 48_000)
            XCTAssertTrue(passed)
            XCTAssertEqual(ptrs[0][0], 0.0)
            XCTAssertEqual(ptrs[0][1], 0.0)
            XCTAssertEqual(ptrs[0][2], 0.0)
            XCTAssertEqual(ptrs[0][3], 0.5, accuracy: 1e-6)
            let snap = gate.meterSnapshot()
            XCTAssertTrue(snap.rawInputRMS.isFinite)
            XCTAssertTrue(snap.rawInputPeak.isFinite)
            XCTAssertTrue(snap.outputRMS.isFinite)
            XCTAssertEqual(snap.outputPeak, 0.5, accuracy: 1e-6)
        }

        // Empty buffers & degenerate parameters must never crash
        withBuffer(frames: 1, fill: 0.0) { base, _ in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 0, frameCount: 1, sampleRateHz: 48_000))
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 0, sampleRateHz: 48_000))
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: -1, frameCount: 1, sampleRateHz: 0))
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 1, sampleRateHz: 0, sampleScale: .nan))
        }
    }

    func testInStreamAudioGateProlongedSilenceHardwareMutePolicy() {
        let gate = MumboInStreamAudioGate(mode: .ptt, blankingSeconds: 0.0)
        withBuffer(frames: 128, fill: 0.1) { base, _ in
            _ = gate.processInPlace(channels: base, channelCount: 1, frameCount: 128, sampleRateHz: 48_000)
        }
        let closedAt = gate.meterSnapshot().closedSinceUptimeNs
        XCTAssertGreaterThan(closedAt, 0)

        XCTAssertFalse(gate.shouldHardwareMuteForProlongedSilence(
            policy: MumboHardwareMutePolicy(idleHardwareMuteAfterSeconds: nil),
            nowUptimeNs: closedAt + 120_000_000_000
        ))
        XCTAssertFalse(gate.shouldHardwareMuteForProlongedSilence(
            policy: MumboHardwareMutePolicy(idleHardwareMuteAfterSeconds: 30.0),
            nowUptimeNs: closedAt + 29_000_000_000
        ))
        XCTAssertTrue(gate.shouldHardwareMuteForProlongedSilence(
            policy: MumboHardwareMutePolicy(idleHardwareMuteAfterSeconds: 30.0),
            nowUptimeNs: closedAt + 30_000_000_000
        ))

        gate.setPTTActive(true)
        withBuffer(frames: 128, fill: 0.1) { base, _ in
            _ = gate.processInPlace(channels: base, channelCount: 1, frameCount: 128, sampleRateHz: 48_000)
        }
        XCTAssertFalse(gate.shouldHardwareMuteForProlongedSilence(
            policy: MumboHardwareMutePolicy(idleHardwareMuteAfterSeconds: 1.0),
            nowUptimeNs: closedAt + 120_000_000_000
        ))
    }

    func testInStreamAudioGateConcurrentStressZeroCrash() {
        let gate = MumboInStreamAudioGate(mode: .vad)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let modes: [MumboInStreamTransmitMode] = [.vad, .ptt, .continuous]
            for i in 0..<2_000 {
                gate.setMode(modes[i % modes.count], blankingSeconds: 0.005)
                gate.setPTTActive(i % 2 == 0)
                gate.setSelfMuted(i % 7 == 0)
                gate.updateVADConfiguration(MumboVADConfiguration(lowerThreshold: 0.05, upperThreshold: 0.25))
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            self.withBuffer(channels: 2, frames: 128, fill: 0.3) { base, _ in
                for _ in 0..<2_000 {
                    _ = gate.processInPlace(channels: base, channelCount: 2, frameCount: 128, sampleRateHz: 48_000)
                }
            }
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        let snap = gate.meterSnapshot()
        XCTAssertTrue(snap.rawInputRMS.isFinite)
        XCTAssertTrue(snap.outputRMS.isFinite)
    }

    // MARK: - 4-Whitelist Audio Ownership State Machine & Coordinator

    func testFourWhitelistLeasesAndIdleAmbientRule() throws {
        var state = MumboAudioOwnershipState()
        XCTAssertEqual(state.mode, .idleAmbient)
        XCTAssertFalse(state.isMicrophoneActive)

        // Releasing when empty never emits hardware actions
        XCTAssertEqual(state.release(.inputSettings, nowUptimeNs: 1_000), [])
        XCTAssertEqual(state.mode, .idleAmbient)

        // Every whitelist lease activates cleanly and returns to idleAmbient on release
        for lease in [MumboAudioOwnershipLease.vadOnboarding, .inputSettings, .audioMixer] {
            let acquireActions = try state.acquire(lease, nowUptimeNs: 2_000)
            XCTAssertEqual(acquireActions, [.startLocalMonitor])
            XCTAssertEqual(state.mode, .localMonitor)

            let releaseActions = state.release(lease, nowUptimeNs: 3_000)
            XCTAssertEqual(releaseActions, [.stopLocalMonitor, .deactivateToAmbient])
            XCTAssertEqual(state.mode, .idleAmbient)
        }

        let callAcquire = try state.acquire(.activeCall, nowUptimeNs: 4_000)
        XCTAssertEqual(callAcquire, [.enterActiveCall])
        XCTAssertEqual(state.mode, .activeVoiceCall)
        let callRelease = state.release(.activeCall, nowUptimeNs: 5_000)
        XCTAssertEqual(callRelease, [.leaveActiveCall, .deactivateToAmbient])
        XCTAssertEqual(state.mode, .idleAmbient)
    }

    func testPreserveTokenHandoffInputSettingsToVADOnboardingWithoutGlitch() throws {
        var state = MumboAudioOwnershipState()
        XCTAssertEqual(try state.acquire(.inputSettings, nowUptimeNs: 0), [.startLocalMonitor])

        // Begin preserve handoff before dismissing settings
        let token = state.beginPreserveHandoff(
            from: .inputSettings,
            to: .vadOnboarding,
            timeoutSeconds: 5.0,
            nowUptimeNs: 1_000_000_000
        )

        // Dismiss inputSettings: mic stays warm, zero stopLocalMonitor!
        XCTAssertEqual(state.release(.inputSettings, nowUptimeNs: 1_100_000_000), [])
        XCTAssertEqual(state.mode, .localMonitor)

        // Present vadOnboarding with preserve token: consumes token seamlessly, zero restart!
        XCTAssertEqual(
            try state.acquire(.vadOnboarding, preserveToken: token, nowUptimeNs: 1_200_000_000),
            []
        )
        XCTAssertEqual(state.mode, .localMonitor)
        XCTAssertTrue(state.preserveTokens.isEmpty)

        // Closing vadOnboarding releases mic back to idle ambient
        XCTAssertEqual(
            state.release(.vadOnboarding, nowUptimeNs: 2_000_000_000),
            [.stopLocalMonitor, .deactivateToAmbient]
        )
        XCTAssertEqual(state.mode, .idleAmbient)
    }

    func testPreserveTokenExpiryAndInvalidTokenAndTimeoutRelease() throws {
        var state = MumboAudioOwnershipState()
        _ = try state.acquire(.inputSettings, nowUptimeNs: 0)
        let token = state.beginPreserveHandoff(
            from: .inputSettings,
            to: .vadOnboarding,
            timeoutSeconds: 2.0,
            nowUptimeNs: 1_000_000_000
        )
        _ = state.release(.inputSettings, nowUptimeNs: 1_100_000_000)
        XCTAssertEqual(state.mode, .localMonitor)

        // Wrong target lease throws invalidPreserveToken
        XCTAssertThrowsError(try state.acquire(.audioMixer, preserveToken: token, nowUptimeNs: 1_200_000_000)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .invalidPreserveToken)
        }

        // Sweep after timeout auto-releases mic
        XCTAssertEqual(
            state.sweepExpiredTokens(nowUptimeNs: 3_000_000_000),
            [.stopLocalMonitor, .deactivateToAmbient]
        )
        XCTAssertEqual(state.mode, .idleAmbient)

        // Real coordinator auto-timeout
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        try coordinator.acquire(.inputSettings)
        _ = coordinator.beginPreserveHandoff(from: .inputSettings, to: .vadOnboarding, timeoutSeconds: 0.08)
        coordinator.release(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        let exp = expectation(description: "preserve token timeout releases mic")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if coordinator.currentMode == .idleAmbient {
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 1.0)
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "deactivateToAmbient"])
    }

    func testSerialLocalMonitorToActiveCallHandoffAndDriverRollback() throws {
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        // Driver failure rolls back state cleanly
        driver.failNextStartLocalMonitor = true
        XCTAssertThrowsError(try coordinator.acquire(.audioMixer))
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertTrue(coordinator.activeLeases.isEmpty)

        // Valid local monitor -> active call serial handoff
        try coordinator.acquire(.audioMixer)
        try coordinator.acquire(.activeCall)
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "enterActiveCall"])

        // Releasing active call restores local monitor while audioMixer remains open
        coordinator.release(.activeCall)
        coordinator.release(.audioMixer)
        XCTAssertEqual(driver.actions, [
            "startLocalMonitor",
            "stopLocalMonitor",
            "enterActiveCall",
            "leaveActiveCall",
            "startLocalMonitor",
            "stopLocalMonitor",
            "deactivateToAmbient"
        ])
    }

    func testCoordinatorFastFailsOnDeniedAndRestrictedPermissions() async {
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        driver.permissionStatus = .denied
        XCTAssertThrowsError(try coordinator.acquire(.inputSettings)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .microphonePermissionDenied)
        }
        do {
            try await coordinator.acquireWithPermissionCheck(.activeCall)
            XCTFail("Expected microphonePermissionDenied")
        } catch let err as MumboAudioSessionError {
            XCTAssertEqual(err, .microphonePermissionDenied)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        driver.permissionStatus = .restricted
        XCTAssertThrowsError(try coordinator.acquire(.audioMixer)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .microphonePermissionRestricted)
        }

        driver.permissionStatus = .undetermined
        driver.requestResult = false
        do {
            try await coordinator.acquireWithPermissionCheck(.vadOnboarding)
            XCTFail("Expected microphonePermissionDenied")
        } catch let err as MumboAudioSessionError {
            XCTAssertEqual(err, .microphonePermissionDenied)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(driver.requestCount, 1)
        XCTAssertEqual(driver.actions, [])
    }

    // MARK: - 5s Bidirectional Callback Health Watchdog

    func testWatchdogSilenceIsNotAStall() {
        let tracker = MumboAudioCallbackHealthTracker()
        let startNs: UInt64 = 1_000_000_000
        tracker.beginMonitoring(nowUptimeNs: startNs)

        var watchdog = MumboAudioHealthWatchdog()
        watchdog.setActiveCall(true)

        // Simulate 60 seconds of completely silent audio callbacks arriving every 20ms
        for step in 1...60 {
            let now = startNs + UInt64(step) * 1_000_000_000
            tracker.recordInputCallback(uptimeNs: now - 20_000_000)
            tracker.recordOutputCallback(uptimeNs: now - 20_000_000)
            let decision = watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: now)
            XCTAssertEqual(decision, .healthy)
        }
    }

    func testWatchdogFiveSecondStallExponentialBackoffDedupAndClockSafety() {
        let tracker = MumboAudioCallbackHealthTracker()
        let startNs: UInt64 = 10_000_000_000
        tracker.beginMonitoring(nowUptimeNs: startNs)

        var watchdog = MumboAudioHealthWatchdog()
        watchdog.setActiveCall(true)

        // Exactly 5.0s elapsed is not > 5s yet
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: startNs + 5_000_000_000),
            .healthy
        )

        // Keep output alive, stall input past 5s -> triggers recovery #1 with 1s backoff & alert
        let t1 = startNs + 5_100_000_000
        tracker.recordOutputCallback(uptimeNs: t1)
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: t1),
            .triggerRecovery(directions: [.input], attempt: 1, nextBackoffSeconds: 1.0, notifyUser: true)
        )

        // Check before backoff expires -> deduplicated waiting state
        let tWait = t1 + 500_000_000
        tracker.recordOutputCallback(uptimeNs: tWait)
        if case let .stalledWaitingBackoff(dirs, remaining) = watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: tWait) {
            XCTAssertEqual(dirs, [.input])
            XCTAssertEqual(remaining, 0.5, accuracy: 0.01)
        } else {
            XCTFail("Expected stalledWaitingBackoff")
        }

        // Verify 2s, 4s, 8s, 16s, 16s progression with notifyUser == false (deduplicated)
        let expectedBackoffs: [(Int, TimeInterval)] = [(2, 2.0), (3, 4.0), (4, 8.0), (5, 16.0), (6, 16.0)]
        var cursor = t1 + 1_000_000_000
        for (expectedAttempt, expectedDelay) in expectedBackoffs {
            tracker.recordOutputCallback(uptimeNs: cursor)
            XCTAssertEqual(
                watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: cursor),
                .triggerRecovery(directions: [.input], attempt: expectedAttempt, nextBackoffSeconds: expectedDelay, notifyUser: false)
            )
            cursor += UInt64(expectedDelay * 1_000_000_000.0)
        }

        // Clock inversion never underflows
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: 0),
            .healthy
        )

        // Recovery clears state; next output-only stall notifies again
        let recoveredAt = cursor + 1_000_000_000
        tracker.recordInputCallback(uptimeNs: recoveredAt)
        tracker.recordOutputCallback(uptimeNs: recoveredAt)
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: recoveredAt),
            .healthy
        )

        let outputStalledAt = recoveredAt + 6_000_000_000
        tracker.recordInputCallback(uptimeNs: outputStalledAt)
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: outputStalledAt),
            .triggerRecovery(directions: [.output], attempt: 1, nextBackoffSeconds: 1.0, notifyUser: true)
        )
    }

    // MARK: - iOS 1.5s Bluetooth Route-Change Mute Intent Lock

    func testBluetoothMuteIntentLockProtectsMuteIntentForOneAndHalfSeconds() {
        var lock = MumboBluetoothMuteIntentLock()
        let t0: UInt64 = 5_000_000_000

        lock.lock(savedMuted: true, nowUptimeNs: t0)
        XCTAssertTrue(lock.isLocked(nowUptimeNs: t0))
        XCTAssertFalse(lock.shouldAcceptSystemMuteCallback(systemMuted: false, nowUptimeNs: t0 + 500_000_000))
        XCTAssertTrue(lock.shouldAcceptSystemMuteCallback(systemMuted: true, nowUptimeNs: t0 + 1_000_000_000))
        XCTAssertFalse(lock.shouldAcceptSystemMuteCallback(systemMuted: false, nowUptimeNs: t0 + 1_499_999_999))

        // Unlocked at exactly 1.5s
        XCTAssertFalse(lock.isLocked(nowUptimeNs: t0 + 1_500_000_000))
        XCTAssertTrue(lock.shouldAcceptSystemMuteCallback(systemMuted: false, nowUptimeNs: t0 + 1_500_000_000))

        // Explicit user mute toggle immediately overrides active lock
        lock.lock(savedMuted: true, nowUptimeNs: t0 + 2_000_000_000)
        lock.userExplicitlySetMute(false)
        XCTAssertFalse(lock.isLocked(nowUptimeNs: t0 + 2_100_000_000))
        XCTAssertTrue(lock.shouldAcceptSystemMuteCallback(systemMuted: false, nowUptimeNs: t0 + 2_100_000_000))
    }

    // MARK: - PR #224 Review Regression Tests

    func testModeChangeHandlerReentrancyDoesNotDeadlock() throws {
        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [MumboAudioSessionCategoryMode] = []
            func append(_ mode: MumboAudioSessionCategoryMode) {
                lock.lock()
                values.append(mode)
                lock.unlock()
            }
            func snapshot() -> [MumboAudioSessionCategoryMode] {
                lock.lock()
                defer { lock.unlock() }
                return values
            }
        }
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let observedModes = ModeBox()
        let exp = expectation(description: "re-entrant modeChangeHandler completes without deadlock")
        exp.expectedFulfillmentCount = 2

        coordinator.setModeChangeHandler { mode in
            // Re-entering coordinator getters synchronously must never deadlock dispatch_sync.
            let current = coordinator.currentMode
            _ = coordinator.activeLeases
            _ = coordinator.isMicrophoneActive
            XCTAssertEqual(current, mode)
            observedModes.append(mode)
            exp.fulfill()
        }

        try coordinator.acquire(.inputSettings)
        coordinator.release(.inputSettings)
        wait(for: [exp], timeout: 1.0)
        XCTAssertEqual(observedModes.snapshot(), [.localMonitor, .idleAmbient])
    }

    func testPreserveTokenDriverFailureKeepsExpiryTimerAlive() throws {
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        try coordinator.acquire(.inputSettings)
        let token = coordinator.beginPreserveHandoff(
            from: .inputSettings,
            to: .activeCall,
            timeoutSeconds: 0.15
        )
        coordinator.release(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        // Force enterActiveCallMode to throw AFTER stopLocalMonitor runs;
        // state rolls back to localMonitor (compensating startLocalMonitor) AND
        // the original preserve-token expiry timer remains armed and auto-releases.
        driver.failNextEnterActiveCall = true
        XCTAssertThrowsError(try coordinator.acquire(.activeCall, preserveToken: token)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .driverFailure("simulated active call failure"))
        }
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        let exp = expectation(description: "original preserve token expiry still releases mic")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if coordinator.currentMode == .idleAmbient {
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 1.0)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertEqual(driver.actions, [
            "startLocalMonitor",
            "stopLocalMonitor",
            "startLocalMonitor",
            "stopLocalMonitor",
            "deactivateToAmbient"
        ])
    }

    func testMultiStepActiveCallFailureCompensatesOrDegradesCleanly() throws {
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        // Case 1: enterActiveCallMode fails -> stopLocalMonitor is compensated with startLocalMonitor
        try coordinator.acquire(.audioMixer)
        driver.failNextEnterActiveCall = true
        XCTAssertThrowsError(try coordinator.acquire(.activeCall))
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(coordinator.activeLeases, [.audioMixer])
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "startLocalMonitor"])

        // Case 2: both enterActiveCallMode AND compensating startLocalMonitor fail -> degrade honestly to idleAmbient
        driver.actions.removeAll()
        driver.failNextEnterActiveCall = true
        driver.failNextStartLocalMonitor = true
        XCTAssertThrowsError(try coordinator.acquire(.activeCall))
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertTrue(coordinator.activeLeases.isEmpty)
        XCTAssertEqual(driver.actions, ["stopLocalMonitor", "deactivateToAmbient"])
    }

    func testSkipPermissionCheckAllowsListenOnlyJoinWhenDenied() throws {
        let driver = RecordingAudioSessionDriver()
        driver.permissionStatus = .denied
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        // Normal mic-capturing acquire still fast-fails
        XCTAssertThrowsError(try coordinator.acquire(.activeCall)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .microphonePermissionDenied)
        }

        // Listen-only / deafened join skips permission check cleanly
        try coordinator.acquire(.activeCall, skipPermissionCheck: true)
        XCTAssertEqual(coordinator.currentMode, .activeVoiceCall)
        coordinator.release(.activeCall)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
    }

    func testWatchdogMonitorInputFalseSuppressesInputStallAndKeepsOutputStall() {
        let tracker = MumboAudioCallbackHealthTracker()
        let startNs: UInt64 = 1_000_000_000
        tracker.beginMonitoring(nowUptimeNs: startNs)

        var watchdog = MumboAudioHealthWatchdog()
        watchdog.setActiveCall(true)

        // With input intentionally paused (deafened / idle hardware muted / explicit hardware mute),
        // even 30s without input callbacks must NOT trigger input stall recovery or alerts.
        let t1 = startNs + 30_000_000_000
        tracker.recordOutputCallback(uptimeNs: t1)
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: t1, monitorInput: false),
            .healthy
        )

        // Output stall while input is paused MUST still trigger output-only recovery.
        let t2 = t1 + 6_000_000_000
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: t2, monitorInput: false),
            .triggerRecovery(directions: [.output], attempt: 1, nextBackoffSeconds: 1.0, notifyUser: true)
        )

        // Once both resume with fresh timestamps, watchdog returns cleanly to healthy.
        let t3 = t2 + 1_000_000_000
        tracker.recordInputCallback(uptimeNs: t3)
        tracker.recordOutputCallback(uptimeNs: t3)
        XCTAssertEqual(
            watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: t3, monitorInput: true),
            .healthy
        )
    }

    // MARK: - 32-Bucket Lock-Free Callback Latency Histogram

    func testLatencyHistogramBucketMappingAndEmptySnapshot() {
        let histogram = MumboAudioLatencyHistogram()
        XCTAssertEqual(histogram.snapshot(), .empty)
        XCTAssertEqual(histogram.snapshot().buckets.count, 32)

        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 0), 0)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 1), 1)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 2), 2)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 3), 2)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 4), 3)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 511), 9)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 512), 10)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: 1 << 30), 31)
        XCTAssertEqual(MumboAudioLatencyHistogram.bucketIndex(forMicroseconds: .max), 31)
    }

    func testLatencyHistogramPercentilesAvgMaxAndReset() {
        let histogram = MumboAudioLatencyHistogram()

        // 95 samples at 50 us (bucket 6: [32, 64))
        for _ in 0..<95 {
            histogram.recordDurationNs(50_000)
        }
        // 4 samples at 300 us (bucket 9: [256, 512))
        for _ in 0..<4 {
            histogram.recordDurationNs(300_000)
        }
        // 1 sample at 1_500 us (bucket 11: [1024, 2048))
        histogram.recordDurationNs(1_500_000)

        let snap = histogram.snapshot()
        XCTAssertEqual(snap.sampleCount, 100)
        XCTAssertEqual(snap.buckets.reduce(0, +), 100)
        // Exact average: (95*50 + 4*300 + 1*1500) / 100 = 74.5 us
        XCTAssertEqual(snap.avgMicroseconds, 74.5, accuracy: 0.001)
        XCTAssertEqual(snap.maxMicroseconds, 1_500.0, accuracy: 0.001)
        // Rank 95 falls in bucket 6 -> upper bound 64 us
        XCTAssertEqual(snap.p95Microseconds, 64.0, accuracy: 0.001)
        // Rank 99 falls in bucket 9 -> upper bound 512 us
        XCTAssertEqual(snap.p99Microseconds, 512.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(snap.p95Microseconds, snap.p99Microseconds)
        XCTAssertLessThanOrEqual(snap.p99Microseconds, snap.maxMicroseconds)

        histogram.reset()
        XCTAssertEqual(histogram.snapshot(), .empty)
    }

    func testLatencyHistogramSamplesOneInEightCallbacks() {
        let tracker = MumboAudioCallbackHealthTracker()
        tracker.beginMonitoring(nowUptimeNs: 1_000_000_000)

        var sampledCount = 0
        for _ in 0..<80 {
            if tracker.shouldSampleInputLatency() {
                sampledCount += 1
                tracker.recordInputCallbackDuration(120_000)
            }
        }
        XCTAssertEqual(sampledCount, 10)
        let inputSnap = tracker.latencySnapshot(for: .input)
        XCTAssertEqual(inputSnap.sampleCount, 10)
        XCTAssertEqual(inputSnap.avgMicroseconds, 120.0, accuracy: 0.001)
        XCTAssertEqual(tracker.latencySnapshot(for: .output), .empty)

        // beginMonitoring resets both histograms cleanly
        tracker.beginMonitoring(nowUptimeNs: 2_000_000_000)
        XCTAssertEqual(tracker.latencySnapshot(for: .input), .empty)
    }

    func testLatencyHistogramConcurrentStressZeroRace() {
        let histogram = MumboAudioLatencyHistogram()
        let group = DispatchGroup()
        let writerIterations = 2_000

        for writer in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                for i in 0..<writerIterations {
                    histogram.recordDurationNs(UInt64(((writer + 1) * 10 + (i % 50)) * 1_000))
                }
                group.leave()
            }
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            for _ in 0..<500 {
                let s = histogram.snapshot()
                XCTAssertTrue(s.avgMicroseconds.isFinite)
                XCTAssertLessThanOrEqual(s.p95Microseconds, s.p99Microseconds)
                XCTAssertLessThanOrEqual(s.p99Microseconds, s.maxMicroseconds)
            }
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        let finalSnap = histogram.snapshot()
        XCTAssertEqual(finalSnap.sampleCount, UInt64(4 * writerIterations))
        XCTAssertEqual(finalSnap.buckets.reduce(0, +), UInt64(4 * writerIterations))
    }

    // MARK: - Route-Change Debounce & Hot-Plug Fallback

    func testRouteChangeDebouncerIgnoresUnrelatedChurnAndCapsDeadline() {
        let base = MumboAudioRouteFingerprint(
            selectedInputDeviceID: "usb-mic",
            selectedOutputDeviceID: "studio-dac",
            isSelectedInputAlive: true,
            isSelectedOutputAlive: true,
            sampleRateHz: 48_000,
            inputChannels: 1,
            outputChannels: 2
        )
        var debouncer = MumboAudioRouteChangeDebouncer(
            debounceIntervalSeconds: 0.15,
            maxDeadlineSeconds: 0.60
        )
        debouncer.setBaseline(base)

        // Identical fingerprint (e.g., unrelated peripheral plugged or VPIO metadata update) is ignored.
        XCTAssertEqual(debouncer.ingest(base, nowUptimeNs: 1_000_000_000), .ignoredUnchanged)

        // Rapid format bursts push debounce forward, but are strictly capped at pendingSince + 600ms.
        let t0: UInt64 = 10_000_000_000
        let changedRate = MumboAudioRouteFingerprint(
            selectedInputDeviceID: "usb-mic",
            selectedOutputDeviceID: "studio-dac",
            isSelectedInputAlive: true,
            isSelectedOutputAlive: true,
            sampleRateHz: 44_100,
            inputChannels: 1,
            outputChannels: 2
        )
        let d1 = debouncer.ingest(changedRate, nowUptimeNs: t0)
        XCTAssertEqual(d1, .debouncePending(deadlineUptimeNs: t0 + 150_000_000))

        // At +100ms, deadline slides to +250ms.
        XCTAssertEqual(
            debouncer.ingest(changedRate, nowUptimeNs: t0 + 100_000_000),
            .debouncePending(deadlineUptimeNs: t0 + 250_000_000)
        )

        // At +500ms, desired +650ms is capped strictly at +600ms.
        XCTAssertEqual(
            debouncer.ingest(changedRate, nowUptimeNs: t0 + 500_000_000),
            .debouncePending(deadlineUptimeNs: t0 + 600_000_000)
        )

        // Polling 1ns before cap still waits; at cap emits rebuildRequired(.formatChanged).
        XCTAssertEqual(
            debouncer.poll(nowUptimeNs: t0 + 599_999_999),
            .debouncePending(deadlineUptimeNs: t0 + 600_000_000)
        )
        XCTAssertEqual(
            debouncer.poll(nowUptimeNs: t0 + 600_000_000),
            .rebuildRequired(reason: .formatChanged)
        )

        // Transient change reverting to baseline cancels pending debounce without rebuilding.
        let t2: UInt64 = 20_000_000_000
        let transient = MumboAudioRouteFingerprint(
            selectedInputDeviceID: "usb-mic",
            selectedOutputDeviceID: "studio-dac",
            isSelectedInputAlive: true,
            isSelectedOutputAlive: true,
            sampleRateHz: 96_000,
            inputChannels: 1,
            outputChannels: 2
        )
        XCTAssertEqual(
            debouncer.ingest(transient, nowUptimeNs: t2),
            .debouncePending(deadlineUptimeNs: t2 + 150_000_000)
        )
        XCTAssertEqual(debouncer.ingest(changedRate, nowUptimeNs: t2 + 50_000_000), .ignoredUnchanged)
        XCTAssertEqual(debouncer.poll(nowUptimeNs: t2 + 500_000_000), .ignoredUnchanged)
    }

    func testRouteChangeDebouncerUnplugFallbackAndToastMessages() {
        let base = MumboAudioRouteFingerprint(
            selectedInputDeviceID: "headset-mic",
            selectedOutputDeviceID: "headset-out",
            isSelectedInputAlive: true,
            isSelectedOutputAlive: true,
            sampleRateHz: 48_000,
            inputChannels: 1,
            outputChannels: 2
        )
        var debouncer = MumboAudioRouteChangeDebouncer(
            debounceIntervalSeconds: 0.15,
            maxDeadlineSeconds: 0.60
        )
        debouncer.setBaseline(base)

        let unpluggedInput = MumboAudioRouteFingerprint(
            selectedInputDeviceID: "headset-mic",
            selectedOutputDeviceID: "headset-out",
            isSelectedInputAlive: false,
            isSelectedOutputAlive: true,
            sampleRateHz: 48_000,
            inputChannels: 1,
            outputChannels: 2
        )
        let t0: UInt64 = 1_000_000_000
        XCTAssertEqual(
            debouncer.ingest(unpluggedInput, nowUptimeNs: t0),
            .debouncePending(deadlineUptimeNs: t0 + 150_000_000)
        )
        XCTAssertEqual(
            debouncer.poll(nowUptimeNs: t0 + 150_000_000),
            .fallbackToDefault(directions: [.input], reason: .deviceUnplugged)
        )

        XCTAssertEqual(
            MumboAudioRouteChangeDebouncer.fallbackToastMessage(
                directions: [.input],
                deviceNames: [.input: "Headset Mic"]
            ),
            "Microphone \"Headset Mic\" disconnected. Switched to System Default."
        )
        XCTAssertEqual(
            MumboAudioRouteChangeDebouncer.fallbackToastMessage(
                directions: [.output],
                deviceNames: [.output: "Studio DAC"]
            ),
            "Speaker \"Studio DAC\" disconnected. Switched to System Default."
        )
        XCTAssertEqual(
            MumboAudioRouteChangeDebouncer.fallbackToastMessage(directions: [.input, .output]),
            "Audio devices disconnected. Switched to System Default."
        )
    }

    func testDetectDisconnectedRoutePortsForIOSOldDeviceUnavailable() {
        let btIn = MumboAudioRoutePortDescriptor(id: "bt-hfp-in", name: "AirPods Pro")
        let btOut = MumboAudioRoutePortDescriptor(id: "bt-hfp-out", name: "AirPods Pro")
        let wiredOut = MumboAudioRoutePortDescriptor(id: "wired-out", name: "Headphones")
        let builtInIn = MumboAudioRoutePortDescriptor(id: "builtin-in", name: "iPhone Microphone")
        let builtInOut = MumboAudioRoutePortDescriptor(id: "builtin-out", name: "Speaker")

        // Simultaneous Bluetooth headset unplug: currentRoute already switched to built-in mic/speaker.
        let bothDelta = MumboAudioRouteChangeDebouncer.detectDisconnectedRoutePorts(
            previousInputs: [btIn],
            currentInputs: [builtInIn],
            previousOutputs: [btOut],
            currentOutputs: [builtInOut]
        )
        XCTAssertEqual(bothDelta.directions, [.input, .output])
        XCTAssertEqual(bothDelta.disconnectedDeviceNames[.input], "AirPods Pro")
        XCTAssertEqual(bothDelta.disconnectedDeviceNames[.output], "AirPods Pro")
        XCTAssertEqual(
            MumboAudioRouteChangeDebouncer.fallbackToastMessage(
                directions: bothDelta.directions,
                deviceNames: bothDelta.disconnectedDeviceNames
            ),
            "Audio devices disconnected. Switched to System Default."
        )

        // Output-only wired headphone unplug.
        let outputDelta = MumboAudioRouteChangeDebouncer.detectDisconnectedRoutePorts(
            previousInputs: [builtInIn],
            currentInputs: [builtInIn],
            previousOutputs: [wiredOut],
            currentOutputs: [builtInOut]
        )
        XCTAssertEqual(outputDelta.directions, [.output])
        XCTAssertEqual(outputDelta.disconnectedDeviceNames, [.output: "Headphones"])
        XCTAssertEqual(
            MumboAudioRouteChangeDebouncer.fallbackToastMessage(
                directions: outputDelta.directions,
                deviceNames: outputDelta.disconnectedDeviceNames
            ),
            "Speaker \"Headphones\" disconnected. Switched to System Default."
        )

        // Input-only unplug.
        let inputDelta = MumboAudioRouteChangeDebouncer.detectDisconnectedRoutePorts(
            previousInputs: [btIn],
            currentInputs: [builtInIn],
            previousOutputs: [builtInOut],
            currentOutputs: [builtInOut]
        )
        XCTAssertEqual(inputDelta.directions, [.input])
        XCTAssertEqual(inputDelta.disconnectedDeviceNames, [.input: "AirPods Pro"])

        // Unchanged / reordered routes produce empty delta (no spurious fallback toast).
        let unchanged = MumboAudioRouteChangeDebouncer.detectDisconnectedRoutePorts(
            previousInputs: [builtInIn, btIn],
            currentInputs: [btIn, builtInIn],
            previousOutputs: [builtInOut],
            currentOutputs: [builtInOut]
        )
        XCTAssertTrue(unchanged.isEmpty)
    }

    // MARK: - Issue #298: Gain + Soft Limiter, Silence Hold Bounds, Continuous Mode & Onboarding Handoff

    func testInStreamAudioGateMicGainAndSoftLimiter() {
        let gate = MumboInStreamAudioGate(mode: .continuous, blankingSeconds: 0.0)
        gate.setInputGain(2.0) // 200%

        // Quiet signal doubles cleanly within knee
        withBuffer(frames: 4, fill: 0.25) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 4, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.5, accuracy: 1e-6)
        }

        // Loud signal at 200% is softly limited strictly below 1.0 without NaN/Inf
        withBuffer(frames: 4, fill: 0.9) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 4, sampleRateHz: 48_000))
            XCTAssertTrue(ptrs[0][0].isFinite)
            XCTAssertGreaterThan(ptrs[0][0], 0.9)
            XCTAssertLessThanOrEqual(ptrs[0][0], 1.0)
            XCTAssertLessThanOrEqual(gate.meterSnapshot().outputPeak, 1.0)
        }

        // LiveKit Int16-scaled Float32 buffer preserves scale while soft-limiting peaks
        let scale: Float = 1.0 / 32_768.0
        withBuffer(frames: 4, fill: 28_000.0) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 4, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertTrue(ptrs[0][0].isFinite)
            XCTAssertGreaterThan(ptrs[0][0], 29_491.0) // > 0.9 full-scale
            XCTAssertLessThanOrEqual(ptrs[0][0], 32_768.0)
        }

        // 0% gain produces silence
        gate.setInputGain(0.0)
        withBuffer(frames: 4, fill: 0.7) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 4, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
            XCTAssertEqual(gate.meterSnapshot().rawInputPeak, 0.0)
        }

        // Out-of-range gain clamps cleanly
        gate.setInputGain(5.0)
        XCTAssertEqual(gate.inputGain, 2.0)
        gate.setInputGain(-1.0)
        XCTAssertEqual(gate.inputGain, 0.0)
        gate.setInputGain(.nan)
        XCTAssertEqual(gate.inputGain, 1.0)
    }

    func testInStreamAudioGateSilenceHold0msAnd300msBoundaries() {
        let belowLowerAmp = powf(10.0, -50.0 / 20.0) // -50 dBFS (0.167 < 0.25)
        let aboveUpperAmp = powf(10.0, -18.0 / 20.0) // -18 dBFS (0.700 >= 0.50)

        // 0ms hold closes immediately on drop below lower threshold
        let zeroHoldGate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: MumboVADConfiguration(
                lowerThreshold: 0.25,
                upperThreshold: 0.50,
                holdDurationSeconds: 0.0,
                minAttackSamples: 1
            ),
            blankingSeconds: 0.0
        )
        withBuffer(frames: 480, fill: aboveUpperAmp) { base, _ in
            XCTAssertTrue(zeroHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
        }
        withBuffer(frames: 480, fill: belowLowerAmp) { base, ptrs in
            XCTAssertFalse(zeroHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }

        // 300ms hold @ 48kHz = 14_400 frames = 30 buffers of 480 frames
        let maxHoldGate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: MumboVADConfiguration(
                lowerThreshold: 0.25,
                upperThreshold: 0.50,
                holdDurationSeconds: 0.30,
                minAttackSamples: 1
            ),
            blankingSeconds: 0.0
        )
        withBuffer(frames: 480, fill: aboveUpperAmp) { base, _ in
            XCTAssertTrue(maxHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
        }
        for frame in 0..<29 {
            withBuffer(frames: 480, fill: belowLowerAmp) { base, _ in
                XCTAssertTrue(
                    maxHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000),
                    "Expected gate open during hold buffer \(frame)"
                )
            }
        }
        withBuffer(frames: 480, fill: belowLowerAmp) { base, ptrs in
            XCTAssertFalse(maxHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }
    }

    @MainActor
    func testVADOnboardingHandoffColdWelcomeAndPreferencesSync() throws {
        let suiteName = "com.mumbo.vad298.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: coordinator,
            userDefaults: defaults,
            preferences: prefs
        )

        // Cold start on Welcome screen must never activate the microphone
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertTrue(driver.actions.isEmpty)
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)

        // Preferences sync continuous mode, silence hold, mic gain, and sidetone
        prefs.transmitMode = .continuous
        prefs.vadSilenceHoldMs = 240
        prefs.inputMicGainPercent = 165.0
        prefs.sidetoneEnabled = true
        prefs.sidetoneVolumePercent = 70.0
        prefs.hasCompletedVADOnboarding = true

        XCTAssertEqual(store.transmitMode, .continuous)
        XCTAssertEqual(transport.lastTransmitMode, .continuous)
        XCTAssertEqual(transport.lastVADConfiguration.holdDurationSeconds, 0.24, accuracy: 1e-6)
        XCTAssertEqual(transport.lastInputMicGain, 1.65, accuracy: 1e-5)

        // Reload from UserDefaults verifies persistence & clamping
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.transmitMode, .continuous)
        XCTAssertEqual(reloaded.vadSilenceHoldMs, 240)
        XCTAssertEqual(reloaded.inputMicGainPercent, 165.0, accuracy: 1e-6)
        XCTAssertTrue(reloaded.sidetoneEnabled)
        XCTAssertEqual(reloaded.sidetoneVolumePercent, 70.0, accuracy: 1e-6)
        XCTAssertTrue(reloaded.hasCompletedVADOnboarding)

        reloaded.vadSilenceHoldMs = 999
        reloaded.inputMicGainPercent = 500.0
        reloaded.sidetoneVolumePercent = -20.0
        XCTAssertEqual(reloaded.vadSilenceHoldMs, 300)
        XCTAssertEqual(reloaded.inputMicGainPercent, 200.0)
        XCTAssertEqual(reloaded.sidetoneVolumePercent, 0.0)

        // Seamless 5s preserve-token handoff: inputSettings -> vadOnboarding -> dismiss
        try store.acquireAudioLease(.inputSettings)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        let token = store.beginVADOnboardingHandoff(timeoutSeconds: 5.0)
        store.releaseAudioLease(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"]) // no stop/start glitch

        try store.enterVADOnboarding(preserveToken: token)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)
        XCTAssertEqual(driver.actions, ["startLocalMonitor"])

        store.exitVADOnboarding()
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "deactivateToAmbient"])

        // Permission-denied path cancels unconsumed token cleanly
        driver.permissionStatus = .denied
        let deniedToken = store.beginVADOnboardingHandoff(timeoutSeconds: 5.0)
        XCTAssertThrowsError(try store.enterVADOnboarding(preserveToken: deniedToken)) { error in
            XCTAssertEqual(error as? MumboAudioSessionError, .microphonePermissionDenied)
        }
        store.exitVADOnboarding(unconsumedToken: deniedToken)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
    }

    func testVADOnboardingHandoffTimeoutAutoReleases() {
        let driver = RecordingAudioSessionDriver()
        let coordinator = MumboAudioSessionCoordinator(driver: driver)

        try? coordinator.acquire(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        _ = coordinator.beginVADOnboardingHandoff(timeoutSeconds: 0.05)
        coordinator.release(.inputSettings)
        XCTAssertEqual(coordinator.currentMode, .localMonitor)

        let exp = expectation(description: "preserve token auto-releases on timeout")
        coordinator.setModeChangeHandler { mode in
            if mode == .idleAmbient {
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(coordinator.currentMode, .idleAmbient)
        XCTAssertEqual(driver.actions, ["startLocalMonitor", "stopLocalMonitor", "deactivateToAmbient"])
    }

    // MARK: - Issue #391: Post-VAD AGC (Speech-Only Envelope Averaging)

    func testPostVADAGCContinuousSpeechNeverDecaysPreVADLevelBelowThreshold() {
        let agcConfig = MumboPostVADAGCConfig(
            targetRMS: 0.18,
            minGain: 0.25,
            maxGain: 4.0,
            envelopeTimeSeconds: 0.12,
            attackTimeSeconds: 0.08,
            releaseTimeSeconds: 0.35
        )
        let vadConfig = MumboVADConfiguration(
            lowerThreshold: 0.08,
            upperThreshold: 0.25,
            holdDurationSeconds: 0.10,
            minAttackSamples: 1
        )
        let gate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: vadConfig,
            blankingSeconds: 0.0,
            postVADAGCEnabled: true,
            postVADAGCConfig: agcConfig
        )

        // Loud continuous speech (0.55) well above upper threshold (0.25) for 3 seconds (300 x 10ms).
        for frame in 0..<300 {
            withBuffer(frames: 480, fill: 0.55) { base, _ in
                let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000)
                XCTAssertTrue(passed, "Gate unexpectedly closed during continuous speech at frame \(frame)")
            }
            let snap = gate.meterSnapshot()
            // Pre-VAD input level must stay strictly unchanged at 0.55, never decayed by AGC.
            XCTAssertEqual(snap.rawInputRMS, 0.55, accuracy: 1e-4)
            XCTAssertGreaterThan(snap.rawInputRMS, vadConfig.upperThreshold)
            XCTAssertTrue(snap.isGateOpen)
            XCTAssertTrue(snap.isAGCActive)
        }

        // Post-VAD output converges smoothly downward toward targetRMS (0.18) without clipping.
        let finalSnap = gate.meterSnapshot()
        XCTAssertEqual(finalSnap.outputRMS, agcConfig.targetRMS, accuracy: 0.02)
        XCTAssertLessThan(finalSnap.agcGain, 0.4)
        XCTAssertGreaterThanOrEqual(finalSnap.agcGain, agcConfig.minGain)
    }

    func testPostVADAGCFreezesCompletelyDuringClosedGateSilenceMuteAndDeafen() {
        let vadConfig = MumboVADConfiguration(
            lowerThreshold: 0.08,
            upperThreshold: 0.20,
            holdDurationSeconds: 0.0,
            minAttackSamples: 1
        )
        let gate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: vadConfig,
            blankingSeconds: 0.0,
            postVADAGCEnabled: true
        )

        // Drive quiet-ish speech above upper threshold so AGC adapts to a non-default state.
        for _ in 0..<80 {
            withBuffer(frames: 480, fill: 0.35) { base, _ in
                XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            }
        }
        let baseline = gate.meterSnapshot()
        XCTAssertTrue(baseline.isAGCActive)
        XCTAssertGreaterThan(baseline.agcEnvelopeRMS, 0.30)
        XCTAssertNotEqual(baseline.agcGain, 1.0)

        // Extended silence (5 seconds = 500 x 10ms) at ~-66 dBFS (0.0 on the [-60, 0] dBFS meter)
        // with closed gate must produce ZERO bit-level change in AGC state.
        for _ in 0..<500 {
            withBuffer(frames: 480, fill: 0.0005) { base, ptrs in
                let passed = gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000)
                XCTAssertFalse(passed)
                XCTAssertEqual(ptrs[0][0], 0.0)
            }
            let silenceSnap = gate.meterSnapshot()
            XCTAssertFalse(silenceSnap.isGateOpen)
            XCTAssertFalse(silenceSnap.isAGCActive)
            XCTAssertEqual(silenceSnap.agcEnvelopeRMS.bitPattern, baseline.agcEnvelopeRMS.bitPattern)
            XCTAssertEqual(silenceSnap.agcGain.bitPattern, baseline.agcGain.bitPattern)
        }

        // Self-muted loud frames must also keep AGC completely frozen.
        gate.setSelfMuted(true)
        for _ in 0..<100 {
            withBuffer(frames: 480, fill: 0.9) { base, ptrs in
                XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
                XCTAssertEqual(ptrs[0][0], 0.0)
            }
            let mutedSnap = gate.meterSnapshot()
            XCTAssertEqual(mutedSnap.agcEnvelopeRMS.bitPattern, baseline.agcEnvelopeRMS.bitPattern)
            XCTAssertEqual(mutedSnap.agcGain.bitPattern, baseline.agcGain.bitPattern)
        }

        // Deafened frames must also keep AGC completely frozen.
        gate.setDeafened(true)
        for _ in 0..<100 {
            withBuffer(frames: 480, fill: 0.9) { base, ptrs in
                XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
                XCTAssertEqual(ptrs[0][0], 0.0)
            }
            let deafSnap = gate.meterSnapshot()
            XCTAssertEqual(deafSnap.agcEnvelopeRMS.bitPattern, baseline.agcEnvelopeRMS.bitPattern)
            XCTAssertEqual(deafSnap.agcGain.bitPattern, baseline.agcGain.bitPattern)
        }
    }

    func testPostVADAGCBoostsQuietSpeechConvergesAndSoftLimitsWithoutNaNOrClipping() {
        let agcConfig = MumboPostVADAGCConfig(
            targetRMS: 0.18,
            minGain: 0.25,
            maxGain: 4.0,
            envelopeTimeSeconds: 0.10,
            attackTimeSeconds: 0.06,
            releaseTimeSeconds: 0.25
        )
        let gate = MumboInStreamAudioGate(
            mode: .continuous,
            blankingSeconds: 0.0,
            postVADAGCEnabled: true,
            postVADAGCConfig: agcConfig
        )

        // Quiet speech (0.06) converges smoothly up toward targetRMS (0.18).
        var previousGain: Float = 1.0
        for _ in 0..<250 {
            withBuffer(frames: 480, fill: 0.06) { base, _ in
                XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            }
            let snap = gate.meterSnapshot()
            XCTAssertGreaterThanOrEqual(snap.agcGain, previousGain - 1e-6)
            XCTAssertLessThanOrEqual(snap.agcGain, agcConfig.maxGain)
            previousGain = snap.agcGain
        }
        let quietSnap = gate.meterSnapshot()
        XCTAssertEqual(quietSnap.outputRMS, agcConfig.targetRMS, accuracy: 0.02)

        // Sudden loud peak + non-finite samples while gain is boosted must soft-limit cleanly to [-1, 1] with zero NaN/Inf.
        withBuffer(frames: 6, fill: 0.9) { base, ptrs in
            ptrs[0][0] = .nan
            ptrs[0][1] = .infinity
            ptrs[0][2] = -.infinity
            ptrs[0][3] = 0.95
            ptrs[0][4] = -0.95
            ptrs[0][5] = 0.5
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 6, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
            XCTAssertEqual(ptrs[0][1], 0.0)
            XCTAssertEqual(ptrs[0][2], 0.0)
            for i in 3..<6 {
                XCTAssertTrue(ptrs[0][i].isFinite)
                XCTAssertLessThanOrEqual(abs(ptrs[0][i]), 1.0)
            }
        }
        let burstSnap = gate.meterSnapshot()
        XCTAssertTrue(burstSnap.outputRMS.isFinite)
        XCTAssertTrue(burstSnap.outputPeak.isFinite)
        XCTAssertLessThanOrEqual(burstSnap.outputPeak, 1.0)

        // Disabling AGC resets state and restores bit-exact pass-through.
        gate.setPostVADAGCEnabled(false)
        withBuffer(frames: 4, fill: 0.42) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 4, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.42, accuracy: 1e-6)
        }
        let bypassedSnap = gate.meterSnapshot()
        XCTAssertFalse(bypassedSnap.isAGCActive)
        XCTAssertEqual(bypassedSnap.agcEnvelopeRMS, 0.0)
        XCTAssertEqual(bypassedSnap.agcGain, 1.0)
    }

    @MainActor
    func testPostVADAGCInt16ScaleAndPreferencesPersistence() {
        let gate = MumboInStreamAudioGate(
            mode: .continuous,
            blankingSeconds: 0.0,
            postVADAGCEnabled: true
        )
        let scale: Float = 1.0 / 32_768.0
        for _ in 0..<150 {
            withBuffer(frames: 480, fill: 19_660.8) { base, ptrs in // 0.6 normalized
                XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
                XCTAssertTrue(ptrs[0][0].isFinite)
                XCTAssertLessThanOrEqual(abs(ptrs[0][0]), 32_768.0)
            }
        }
        let snap = gate.meterSnapshot()
        XCTAssertEqual(snap.rawInputRMS, 0.6, accuracy: 1e-3)
        XCTAssertLessThan(snap.outputRMS, 0.25)

        // Verify MumboPreferencesStore persistence and default (true).
        let suiteName = "com.mumbo.post-vad-agc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(prefs.autoGainControlEnabled)
        prefs.autoGainControlEnabled = false

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(reloaded.autoGainControlEnabled)
    }
}
