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
        let config = MumboVADConfiguration(
            lowerThreshold: 0.10,
            upperThreshold: 0.30,
            holdDurationSeconds: 0.02, // 960 frames @ 48kHz
            minAttackSamples: 2
        )
        let gate = MumboInStreamAudioGate(mode: .vad, vadConfiguration: config, blankingSeconds: 0.0)
        let scale: Float = 1.0 / 32_768.0

        // First loud frame -> attacking (still closed)
        withBuffer(frames: 480, fill: 16_384.0) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }

        // Second loud frame -> open
        withBuffer(frames: 480, fill: 16_384.0) { base, ptrs in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 16_384.0, accuracy: 1e-4)
        }

        // Drop below lower (0.05) -> first 480 frames remain open in hold
        withBuffer(frames: 480, fill: 1_000.0) { base, _ in
            XCTAssertTrue(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
        }

        // Second 480 frames exhaust 960-frame hold -> closed & zeroed
        withBuffer(frames: 480, fill: 1_000.0) { base, ptrs in
            XCTAssertFalse(gate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000, sampleScale: scale))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }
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
        // 0ms hold closes immediately on drop below lower threshold
        let zeroHoldGate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: MumboVADConfiguration(
                lowerThreshold: 0.10,
                upperThreshold: 0.25,
                holdDurationSeconds: 0.0,
                minAttackSamples: 1
            ),
            blankingSeconds: 0.0
        )
        withBuffer(frames: 480, fill: 0.4) { base, _ in
            XCTAssertTrue(zeroHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
        }
        withBuffer(frames: 480, fill: 0.05) { base, ptrs in
            XCTAssertFalse(zeroHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
            XCTAssertEqual(ptrs[0][0], 0.0)
        }

        // 300ms hold @ 48kHz = 14_400 frames = 30 buffers of 480 frames
        let maxHoldGate = MumboInStreamAudioGate(
            mode: .vad,
            vadConfiguration: MumboVADConfiguration(
                lowerThreshold: 0.10,
                upperThreshold: 0.25,
                holdDurationSeconds: 0.30,
                minAttackSamples: 1
            ),
            blankingSeconds: 0.0
        )
        withBuffer(frames: 480, fill: 0.4) { base, _ in
            XCTAssertTrue(maxHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000))
        }
        for frame in 0..<29 {
            withBuffer(frames: 480, fill: 0.05) { base, _ in
                XCTAssertTrue(
                    maxHoldGate.processInPlace(channels: base, channelCount: 1, frameCount: 480, sampleRateHz: 48_000),
                    "Expected gate open during hold buffer \(frame)"
                )
            }
        }
        withBuffer(frames: 480, fill: 0.05) { base, ptrs in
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
}
