import Foundation
import XCTest
@testable import MumboCore

final class ConnectionRecoveryTests: XCTestCase {
    // MARK: - Backoff Policy

    func testReconnectPolicyExponentialBackoffAndCap() {
        let policy = MumboReconnectPolicy(
            baseDelaySeconds: 1.0,
            multiplier: 2.0,
            maxDelaySeconds: 5.0,
            maxAttempts: 6,
            jitterFraction: 0.0
        )

        XCTAssertEqual(policy.delay(forAttempt: 0, jitterUnit: 0.5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 0.5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 2, jitterUnit: 0.5), 2.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 3, jitterUnit: 0.5), 4.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 4, jitterUnit: 0.5), 5.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 100, jitterUnit: 0.5), 5.0, accuracy: 1e-9)
    }

    func testReconnectPolicyJitterClampingAndNonFiniteSafety() {
        let policy = MumboReconnectPolicy(
            baseDelaySeconds: 10.0,
            multiplier: 2.0,
            maxDelaySeconds: 30.0,
            maxAttempts: 5,
            jitterFraction: 0.2
        )

        // Midpoint is zero-offset.
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 0.5), 10.0, accuracy: 1e-9)
        // Extremes clamp cleanly to [0.0, 1.0].
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 0.0), 8.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 1.0), 12.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: -5.0), 8.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 9.0), 12.0, accuracy: 1e-9)
        // Non-finite jitter inputs are safe and bounded.
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: .nan), 10.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: -.infinity), 8.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: .infinity), 12.0, accuracy: 1e-9)

        // Upper jitter must still respect maxDelaySeconds cap.
        XCTAssertEqual(policy.delay(forAttempt: 3, jitterUnit: 1.0), 30.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 3, jitterUnit: 0.5), 30.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 3, jitterUnit: 0.0), 24.0, accuracy: 1e-9)
    }

    func testReconnectPolicyOverflowAndInvalidInitSanitization() {
        let extreme = MumboReconnectPolicy(
            baseDelaySeconds: 1.0,
            multiplier: 10.0,
            maxDelaySeconds: 60.0,
            maxAttempts: -4,
            jitterFraction: 5.0
        )
        XCTAssertEqual(extreme.maxAttempts, 0)
        XCTAssertEqual(extreme.jitterFraction, 1.0)
        XCTAssertEqual(extreme.delay(forAttempt: Int.min, jitterUnit: 0.0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(extreme.delay(forAttempt: Int.max, jitterUnit: 1.0), 60.0, accuracy: 1e-9)
        XCTAssertEqual(extreme.delay(forAttempt: 1_000_000, jitterUnit: 0.5), 60.0, accuracy: 1e-9)

        let invalid = MumboReconnectPolicy(
            baseDelaySeconds: -2.0,
            multiplier: .nan,
            maxDelaySeconds: .infinity,
            maxAttempts: 2,
            jitterFraction: .nan
        )
        XCTAssertEqual(invalid.baseDelaySeconds, 0.0)
        XCTAssertEqual(invalid.multiplier, 1.0)
        XCTAssertEqual(invalid.maxDelaySeconds, 0.0)
        XCTAssertEqual(invalid.jitterFraction, 0.0)
        XCTAssertEqual(invalid.delay(forAttempt: 1, jitterUnit: 0.5), 0.0)
    }

    // MARK: - Disconnect Reasons

    func testDisconnectReasonRetryability() {
        let retryable: [MumboDisconnectReason] = [
            .networkLoss,
            .transportTimeout,
            .serverUnavailable,
            .unexpectedClose(message: "stream reset")
        ]
        for reason in retryable {
            XCTAssertTrue(reason.isRetryable, "Expected retryable: \(reason)")
        }

        let terminal: [MumboDisconnectReason] = [
            .userInitiated,
            .kicked,
            .tokenExpiredOrRevoked,
            .invalidConfiguration,
            .channelFull
        ]
        for reason in terminal {
            XCTAssertFalse(reason.isRetryable, "Expected non-retryable: \(reason)")
        }
    }

    // MARK: - State Machine Transitions

    func testRetryableDisconnectsScheduleBackoffAndExhaustAtMaxAttempts() {
        let policy = MumboReconnectPolicy(
            baseDelaySeconds: 1.0,
            multiplier: 2.0,
            maxDelaySeconds: 10.0,
            maxAttempts: 3,
            jitterFraction: 0.0
        )
        var machine = MumboConnectionRecoveryMachine(policy: policy)
        XCTAssertEqual(machine.state, .idle)

        let startEffect = machine.beginConnect()
        let gen0 = machine.currentGeneration
        XCTAssertEqual(startEffect, .attemptConnect(attempt: 0, generation: gen0))
        XCTAssertEqual(machine.state, .connecting(attempt: 0, generation: gen0))

        // Attempt 1 scheduled with delay 1.0s
        let d1 = machine.didDisconnect(
            reason: .networkLoss,
            generation: gen0,
            isNetworkAvailable: true,
            jitterUnit: 0.5
        )
        let gen1 = machine.currentGeneration
        XCTAssertEqual(d1, .scheduleRetry(delaySeconds: 1.0, attempt: 1, generation: gen1))
        XCTAssertEqual(
            machine.state,
            .reconnecting(attempt: 1, nextDelaySeconds: 1.0, reason: .networkLoss, generation: gen1)
        )

        let f1 = machine.retryTimerFired(generation: gen1)
        let gen2 = machine.currentGeneration
        XCTAssertEqual(f1, .attemptConnect(attempt: 1, generation: gen2))
        XCTAssertEqual(machine.state, .connecting(attempt: 1, generation: gen2))

        // Attempt 2 scheduled with delay 2.0s
        let d2 = machine.didDisconnect(
            reason: .transportTimeout,
            generation: gen2,
            isNetworkAvailable: true,
            jitterUnit: 0.5
        )
        let gen3 = machine.currentGeneration
        XCTAssertEqual(d2, .scheduleRetry(delaySeconds: 2.0, attempt: 2, generation: gen3))

        let f2 = machine.retryTimerFired(generation: gen3)
        let gen4 = machine.currentGeneration
        XCTAssertEqual(f2, .attemptConnect(attempt: 2, generation: gen4))

        // Attempt 3 scheduled with delay 4.0s
        let d3 = machine.didDisconnect(
            reason: .serverUnavailable,
            generation: gen4,
            isNetworkAvailable: true,
            jitterUnit: 0.5
        )
        let gen5 = machine.currentGeneration
        XCTAssertEqual(d3, .scheduleRetry(delaySeconds: 4.0, attempt: 3, generation: gen5))

        let f3 = machine.retryTimerFired(generation: gen5)
        let gen6 = machine.currentGeneration
        XCTAssertEqual(f3, .attemptConnect(attempt: 3, generation: gen6))

        // Fourth failure exceeds maxAttempts (3) -> exhausted
        let d4 = machine.didDisconnect(
            reason: .unexpectedClose(message: "eof"),
            generation: gen6,
            isNetworkAvailable: true,
            jitterUnit: 0.5
        )
        XCTAssertEqual(d4, .surfaceTerminalFailure(reason: .unexpectedClose(message: "eof")))
        XCTAssertEqual(
            machine.state,
            .exhausted(lastReason: .unexpectedClose(message: "eof"), totalAttempts: 3)
        )
    }

    func testDidConnectResetsRetryBudget() {
        let policy = MumboReconnectPolicy(
            baseDelaySeconds: 0.5,
            multiplier: 2.0,
            maxDelaySeconds: 10.0,
            maxAttempts: 2,
            jitterFraction: 0.0
        )
        var machine = MumboConnectionRecoveryMachine(policy: policy)
        _ = machine.beginConnect()
        _ = machine.didDisconnect(reason: .networkLoss, generation: machine.currentGeneration)
        _ = machine.retryTimerFired(generation: machine.currentGeneration)

        // Connected on retry attempt 1
        let connectedEffect = machine.didConnect(roomName: "mumbo-root", generation: machine.currentGeneration)
        XCTAssertEqual(connectedEffect, .none)
        XCTAssertEqual(
            machine.state,
            .connected(roomName: "mumbo-root", generation: machine.currentGeneration)
        )

        // Next transient drop restarts from attempt 1 / baseDelaySeconds
        let retryEffect = machine.didDisconnect(reason: .networkLoss, generation: machine.currentGeneration)
        XCTAssertEqual(
            retryEffect,
            .scheduleRetry(delaySeconds: 0.5, attempt: 1, generation: machine.currentGeneration)
        )
    }

    func testNonRetryableDisconnectsAndUserCancellation() {
        let nonRetryableFailures: [MumboDisconnectReason] = [
            .kicked,
            .tokenExpiredOrRevoked,
            .invalidConfiguration,
            .channelFull
        ]

        for reason in nonRetryableFailures {
            var machine = MumboConnectionRecoveryMachine()
            _ = machine.beginConnect()
            _ = machine.didConnect(roomName: "mumbo-team", generation: machine.currentGeneration)
            let genBefore = machine.currentGeneration

            let effect = machine.didDisconnect(reason: reason, generation: genBefore)
            XCTAssertEqual(effect, .surfaceTerminalFailure(reason: reason))
            XCTAssertEqual(machine.state, .exhausted(lastReason: reason, totalAttempts: 0))
            XCTAssertNotEqual(machine.currentGeneration, genBefore)
        }

        // User-initiated disconnect moves to .idle and cancels pending retries without failure.
        var machine = MumboConnectionRecoveryMachine()
        _ = machine.beginConnect()
        _ = machine.didDisconnect(reason: .networkLoss, generation: machine.currentGeneration)
        let pendingGen = machine.currentGeneration

        let userEffect = machine.didDisconnect(reason: .userInitiated, generation: pendingGen)
        XCTAssertEqual(userEffect, .cancelPendingRetry)
        XCTAssertEqual(machine.state, .idle)
        // Old retry timer is now stale.
        XCTAssertEqual(machine.retryTimerFired(generation: pendingGen), .none)

        // Explicit cancelByUser() cancels pending retry and is idempotent when idle.
        _ = machine.beginConnect()
        _ = machine.didDisconnect(reason: .transportTimeout, generation: machine.currentGeneration)
        XCTAssertEqual(machine.cancelByUser(), .cancelPendingRetry)
        XCTAssertEqual(machine.state, .idle)
        XCTAssertEqual(machine.cancelByUser(), .none)
    }

    func testOfflinePauseAndResumeRespectsMaxAttempts() {
        let policy = MumboReconnectPolicy(
            baseDelaySeconds: 1.0,
            multiplier: 2.0,
            maxDelaySeconds: 8.0,
            maxAttempts: 2,
            jitterFraction: 0.0
        )
        var machine = MumboConnectionRecoveryMachine(policy: policy)
        _ = machine.beginConnect()

        // Disconnect while offline -> pausedOffline without burning an attempt.
        let offlineEffect = machine.didDisconnect(
            reason: .networkLoss,
            generation: machine.currentGeneration,
            isNetworkAvailable: false
        )
        let pausedGen = machine.currentGeneration
        XCTAssertEqual(offlineEffect, .cancelPendingRetry)
        XCTAssertEqual(machine.state, .pausedOffline(generation: pausedGen))

        // Network returns -> schedules retry attempt 1.
        let resumeEffect = machine.networkAvailabilityChanged(isAvailable: true, jitterUnit: 0.5)
        let retry1Gen = machine.currentGeneration
        XCTAssertEqual(resumeEffect, .scheduleRetry(delaySeconds: 1.0, attempt: 1, generation: retry1Gen))
        XCTAssertEqual(
            machine.state,
            .reconnecting(attempt: 1, nextDelaySeconds: 1.0, reason: .networkLoss, generation: retry1Gen)
        )

        // Flapping offline again before timer fires cancels retry and does not waste attempt 1.
        let flapOffline = machine.networkAvailabilityChanged(isAvailable: false)
        XCTAssertEqual(flapOffline, .cancelPendingRetry)
        XCTAssertEqual(machine.state, .pausedOffline(generation: machine.currentGeneration))
        XCTAssertEqual(machine.retryTimerFired(generation: retry1Gen), .none)

        // Online again -> still attempt 1.
        let resumeAgain = machine.networkAvailabilityChanged(isAvailable: true, jitterUnit: 0.5)
        let retry1Gen2 = machine.currentGeneration
        XCTAssertEqual(resumeAgain, .scheduleRetry(delaySeconds: 1.0, attempt: 1, generation: retry1Gen2))

        // Execute attempt 1 -> fails while online -> schedule attempt 2.
        _ = machine.retryTimerFired(generation: retry1Gen2)
        let retry2Effect = machine.didDisconnect(
            reason: .serverUnavailable,
            generation: machine.currentGeneration,
            isNetworkAvailable: true,
            jitterUnit: 0.5
        )
        let retry2Gen = machine.currentGeneration
        XCTAssertEqual(retry2Effect, .scheduleRetry(delaySeconds: 2.0, attempt: 2, generation: retry2Gen))

        // Execute attempt 2 -> fails while offline -> exhausted (maxAttempts = 2 reached).
        _ = machine.retryTimerFired(generation: retry2Gen)
        let finalEffect = machine.didDisconnect(
            reason: .networkLoss,
            generation: machine.currentGeneration,
            isNetworkAvailable: false
        )
        XCTAssertEqual(finalEffect, .surfaceTerminalFailure(reason: .networkLoss))
        XCTAssertEqual(machine.state, .exhausted(lastReason: .networkLoss, totalAttempts: 2))
    }

    func testStaleGenerationCallbacksAreIgnored() {
        var machine = MumboConnectionRecoveryMachine()
        _ = machine.beginConnect()
        let gen1 = machine.currentGeneration

        // Advance to reconnecting (gen2).
        _ = machine.didDisconnect(reason: .networkLoss, generation: gen1)
        let gen2 = machine.currentGeneration
        let stateBeforeStale = machine.state

        XCTAssertEqual(machine.didConnect(roomName: "stale-room", generation: gen1), .none)
        XCTAssertEqual(machine.didDisconnect(reason: .kicked, generation: gen1), .none)
        XCTAssertEqual(machine.retryTimerFired(generation: gen1), .none)
        XCTAssertEqual(machine.state, stateBeforeStale)
        XCTAssertEqual(machine.currentGeneration, gen2)

        // Future mismatched generation is also ignored.
        XCTAssertEqual(machine.didConnect(roomName: "future-room", generation: gen2 + 99), .none)
        XCTAssertEqual(machine.didDisconnect(reason: .networkLoss, generation: gen2 + 99), .none)
        XCTAssertEqual(machine.retryTimerFired(generation: gen2 + 99), .none)
        XCTAssertEqual(machine.state, stateBeforeStale)
        XCTAssertEqual(machine.currentGeneration, gen2)
    }

    func testZeroMaxAttemptsExhaustsImmediatelyOnRetryableDisconnect() {
        let policy = MumboReconnectPolicy(maxAttempts: 0)
        var machine = MumboConnectionRecoveryMachine(policy: policy)
        _ = machine.beginConnect()

        let effect = machine.didDisconnect(reason: .networkLoss, generation: machine.currentGeneration)
        XCTAssertEqual(effect, .surfaceTerminalFailure(reason: .networkLoss))
        XCTAssertEqual(machine.state, .exhausted(lastReason: .networkLoss, totalAttempts: 0))
    }

    func testDidConnectDuringReconnectingCancelsPendingRetry() {
        var machine = MumboConnectionRecoveryMachine()
        _ = machine.beginConnect()
        _ = machine.didDisconnect(reason: .networkLoss, generation: machine.currentGeneration)
        let retryGen = machine.currentGeneration

        let effect = machine.didConnect(roomName: "mumbo-recovered", generation: retryGen)
        XCTAssertEqual(effect, .cancelPendingRetry)
        XCTAssertEqual(machine.state, .connected(roomName: "mumbo-recovered", generation: retryGen))
    }

    // MARK: - Restore Target

    func testSessionRestoreTargetCodableRoundTripHasNoSecrets() throws {
        let target = MumboSessionRestoreTarget(
            canonicalServerURL: "https://voice.example.com:8443",
            channelID: "team-alpha",
            displayName: "Alice",
            wasMuted: true,
            wasDeafened: false
        )

        let data = try JSONEncoder().encode(target)
        let decoded = try JSONDecoder().decode(MumboSessionRestoreTarget.self, from: data)
        XCTAssertEqual(decoded, target)

        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            Set(jsonObject.keys),
            Set(["canonicalServerURL", "channelID", "displayName", "wasMuted", "wasDeafened"])
        )
    }
}
