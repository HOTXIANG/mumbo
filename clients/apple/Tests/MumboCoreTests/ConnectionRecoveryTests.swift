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

// MARK: - Dual-Plane State Machine, Generations, Cooling Ladder & JWT Refresh Tests

private final class DualPlaneStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = NSLock()
    private static var storedHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))? {
        get { handlerLock.withLock { storedHandler } }
        set { handlerLock.withLock { storedHandler = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class DualPlaneConnectionRecoveryTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "com.mumbo.dualplane.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        DualPlaneStubURLProtocol.handler = nil
    }

    override func tearDown() {
        DualPlaneStubURLProtocol.handler = nil
        if let defaultsSuiteName {
            defaults.removePersistentDomain(forName: defaultsSuiteName)
        }
        defaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    private func makeStubClient(baseURL: URL = URL(string: "https://mumbo.example.com")!) -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DualPlaneStubURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func makeHTTPResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private func makeJoinToken(
        channelID: String = "team-a",
        roomName: String = "mumbo-team-a",
        identity: String = "alice",
        token: String = "jwt-secret-placeholder-12345",
        expiresAt: String = "2099-01-01T00:00:00Z",
        serverTime: String? = nil
    ) -> JoinTokenResponse {
        JoinTokenResponse(
            url: "wss://livekit.example.com",
            token: token,
            channelID: channelID,
            roomName: roomName,
            identity: identity,
            displayName: "Alice",
            expiresAt: expiresAt,
            serverTime: serverTime
        )
    }

    // MARK: - Cooling Ladder & Stability Window

    func testLongDisconnectCoolingLadderWithJitter() {
        let policy = MumboReconnectPolicy.longDisconnect
        XCTAssertEqual(policy.delay(forAttempt: 1, jitterUnit: 0.5), 5.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 2, jitterUnit: 0.5), 15.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 3, jitterUnit: 0.5), 30.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 4, jitterUnit: 0.5), 60.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 5, jitterUnit: 0.5), 120.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 6, jitterUnit: 0.5), 300.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 99, jitterUnit: 0.5), 300.0, accuracy: 1e-9)

        // ±15% jitter bounds (upper clamped to maxDelaySeconds = 300s).
        XCTAssertEqual(policy.delay(forAttempt: 4, jitterUnit: 0.0), 51.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 4, jitterUnit: 1.0), 69.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 6, jitterUnit: 0.0), 255.0, accuracy: 1e-9)
        XCTAssertEqual(policy.delay(forAttempt: 6, jitterUnit: 1.0), 300.0, accuracy: 1e-9)
    }

    func testStabilityWindowRequires60SecondsToResetFailureCount() {
        let policy = MumboReconnectPolicy.longDisconnect
        var machine = MumboConnectionRecoveryMachine(policy: policy)
        let t0 = Date(timeIntervalSince1970: 1_000)

        _ = machine.beginConnect()
        _ = machine.didConnect(roomName: "mumbo-root", generation: machine.currentGeneration, connectedAt: t0)

        // Drop #1 -> attempt 1 (5s)
        let d1 = machine.didDisconnect(
            reason: .networkLoss,
            generation: machine.currentGeneration,
            jitterUnit: 0.5,
            disconnectedAt: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(d1, .scheduleRetry(delaySeconds: 5.0, attempt: 1, generation: machine.currentGeneration))
        _ = machine.retryTimerFired(generation: machine.currentGeneration)

        // Reconnect and stay alive only 30s (< 60s stability window).
        _ = machine.didConnect(roomName: "mumbo-root", generation: machine.currentGeneration, connectedAt: t0.addingTimeInterval(15))
        let d2 = machine.didDisconnect(
            reason: .networkLoss,
            generation: machine.currentGeneration,
            jitterUnit: 0.5,
            disconnectedAt: t0.addingTimeInterval(45)
        )
        // Must continue to attempt 2 (15s), NOT reset to 1!
        XCTAssertEqual(d2, .scheduleRetry(delaySeconds: 15.0, attempt: 2, generation: machine.currentGeneration))
        _ = machine.retryTimerFired(generation: machine.currentGeneration)

        // Reconnect and remain stable for 65s (>= 60s).
        _ = machine.didConnect(roomName: "mumbo-root", generation: machine.currentGeneration, connectedAt: t0.addingTimeInterval(60))
        let d3 = machine.didDisconnect(
            reason: .networkLoss,
            generation: machine.currentGeneration,
            jitterUnit: 0.5,
            disconnectedAt: t0.addingTimeInterval(125)
        )
        // Budget reset -> back to attempt 1 (5s).
        XCTAssertEqual(d3, .scheduleRetry(delaySeconds: 5.0, attempt: 1, generation: machine.currentGeneration))
    }

    // MARK: - Disconnect Classification & Terminal Stops

    func testDuplicateIdentityRejectedAndControlPlaneClassification() {
        XCTAssertFalse(MumboDisconnectReason.duplicateIdentityRejected.isRetryable)
        XCTAssertTrue(MumboDisconnectReason.duplicateIdentityRejected.isTerminalStop)
        XCTAssertFalse(MumboDisconnectReason.duplicateIdentityRejected.requiresTokenRefresh)
        XCTAssertNotNil(MumboDisconnectReason.duplicateIdentityRejected.userFacingMessage)

        XCTAssertTrue(MumboDisconnectReason.tokenExpiredOrRevoked.requiresTokenRefresh)
        XCTAssertFalse(MumboDisconnectReason.tokenExpiredOrRevoked.isTerminalStop)

        XCTAssertEqual(
            MumboDisconnectReason.classifyControlPlaneError(statusCode: 409, code: "identity_in_use"),
            .duplicateIdentityRejected
        )
        XCTAssertEqual(
            MumboDisconnectReason.classifyControlPlaneError(statusCode: 401, code: "token_expired"),
            .tokenExpiredOrRevoked
        )
        XCTAssertEqual(
            MumboDisconnectReason.classifyControlPlaneError(statusCode: 503, code: "unavailable"),
            .serverUnavailable
        )
        XCTAssertEqual(
            MumboDisconnectReason.classifyControlPlaneError(statusCode: 403, code: "channel_full"),
            .channelFull
        )
    }

    // MARK: - Dual-Plane Matrix & Generations

    func testDualPlaneHealthMatrix() {
        let full = DualPlaneConnectionHealth(controlPlaneState: .connected, mediaPlaneState: .connected)
        XCTAssertTrue(full.isFullyConnected)
        XCTAssertTrue(full.isVoiceActive)
        XCTAssertEqual(full.splitBrainLabel, "none")

        // Split-Brain A: control plane down/reconnecting while media stays active.
        let splitA = DualPlaneConnectionHealth(
            controlPlaneState: .reconnecting(attempt: 2, nextRetryAt: nil),
            mediaPlaneState: .connected
        )
        XCTAssertFalse(splitA.isFullyConnected)
        XCTAssertTrue(splitA.isVoiceActive)
        XCTAssertTrue(splitA.isControlDownMediaActive)
        XCTAssertEqual(splitA.splitBrainLabel, "control_down_media_active")

        // Split-Brain B: control plane healthy while media is SDK-reconnecting.
        let splitB = DualPlaneConnectionHealth(controlPlaneState: .connected, mediaPlaneState: .sdkReconnecting)
        XCTAssertFalse(splitB.isFullyConnected)
        XCTAssertTrue(splitB.isVoiceActive)
        XCTAssertTrue(splitB.isControlUpMediaRecovering)
        XCTAssertEqual(splitB.splitBrainLabel, "control_up_media_recovering")

        // Both down.
        let bothDown = DualPlaneConnectionHealth(
            controlPlaneState: .reconnecting(attempt: 1, nextRetryAt: nil),
            mediaPlaneState: .reconnecting(attempt: 1, nextRetryAt: nil)
        )
        XCTAssertFalse(bothDown.isVoiceActive)
        XCTAssertTrue(bothDown.areBothDown)
        XCTAssertEqual(bothDown.splitBrainLabel, "both_down")
    }

    func testFourIndependentGenerationCounters() {
        var gens = MumboConnectionGenerations()
        let req1 = gens.nextConnectionRequest()
        let media1 = gens.nextMediaAttempt()
        let ctrl1 = gens.nextControlStream()
        let rec1 = gens.nextReconnect()

        XCTAssertTrue(gens.matchesConnectionRequest(req1))
        XCTAssertTrue(gens.matchesMediaAttempt(media1))
        XCTAssertTrue(gens.matchesControlStream(ctrl1))
        XCTAssertTrue(gens.matchesReconnect(rec1))

        // Advancing controlStreamGeneration must not invalidate media or request generations.
        let ctrl2 = gens.nextControlStream()
        XCTAssertFalse(gens.matchesControlStream(ctrl1))
        XCTAssertTrue(gens.matchesControlStream(ctrl2))
        XCTAssertTrue(gens.matchesConnectionRequest(req1))
        XCTAssertTrue(gens.matchesMediaAttempt(media1))
        XCTAssertTrue(gens.matchesReconnect(rec1))
    }

    // MARK: - Clock-Skew Token Refresh & Toast Cooldown & Path Gate

    func testTokenRefreshScheduleCorrectsServerClockSkewAndCapsLeadAt5Minutes() {
        let localNow = Date(timeIntervalSince1970: 1_700_000_000)
        // Server clock is 120s ahead of local clock; token expires in 600s on server clock -> 600s true TTL.
        let serverTime = localNow.addingTimeInterval(120)
        let expiresAt = serverTime.addingTimeInterval(600)

        let schedule = MumboTokenRefreshSchedule.compute(expiresAt: expiresAt, serverTime: serverTime, localNow: localNow)
        XCTAssertEqual(schedule.clockOffsetSeconds, 120.0, accuracy: 1e-6)
        XCTAssertEqual(schedule.remainingTTLSeconds, 600.0, accuracy: 1e-6)
        // 20% of 600s = 120s (< 300s cap) -> refresh at 480s.
        XCTAssertEqual(schedule.refreshAfterSeconds, 480.0, accuracy: 1e-6)

        // Long TTL (3600s): 20% = 720s, capped at 300s (5m) -> refresh at 3300s.
        let longSchedule = MumboTokenRefreshSchedule.compute(
            expiresAt: localNow.addingTimeInterval(3600),
            serverTime: localNow,
            localNow: localNow
        )
        XCTAssertEqual(longSchedule.refreshAfterSeconds, 3300.0, accuracy: 1e-6)

        // ISO8601 fractional seconds & invalid strings.
        XCTAssertNotNil(
            MumboTokenRefreshSchedule.compute(
                expiresAt: "2026-12-25T10:00:00.123Z",
                serverTime: "2026-12-25T09:50:00Z",
                localNow: localNow
            )
        )
        XCTAssertNil(MumboTokenRefreshSchedule.compute(expiresAt: "not-a-date", localNow: localNow))
    }

    func testToastCooldownAndNetworkPathRecoveryGate() {
        var cooldown = MumboToastCooldown(cooldownSeconds: 4.0)
        let t0 = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(cooldown.shouldEmit(key: "reconnecting", now: t0))
        XCTAssertFalse(cooldown.shouldEmit(key: "reconnecting", now: t0.addingTimeInterval(3.9)))
        XCTAssertTrue(cooldown.shouldEmit(key: "other_key", now: t0.addingTimeInterval(1.0)))
        XCTAssertTrue(cooldown.shouldEmit(key: "reconnecting", now: t0.addingTimeInterval(4.0)))

        var gate = MumboNetworkPathRecoveryGate(minTriggerIntervalSeconds: 1.0)
        XCTAssertFalse(gate.shouldTriggerImmediateReconnect(isNetworkAvailable: false, isWaitingToReconnect: true, now: t0))
        XCTAssertFalse(gate.shouldTriggerImmediateReconnect(isNetworkAvailable: true, isWaitingToReconnect: false, now: t0))
        XCTAssertTrue(gate.shouldTriggerImmediateReconnect(isNetworkAvailable: true, isWaitingToReconnect: true, now: t0))
        XCTAssertFalse(gate.shouldTriggerImmediateReconnect(isNetworkAvailable: true, isWaitingToReconnect: true, now: t0.addingTimeInterval(0.5)))
        XCTAssertTrue(gate.shouldTriggerImmediateReconnect(isNetworkAvailable: true, isWaitingToReconnect: true, now: t0.addingTimeInterval(1.1)))
    }

    // MARK: - API Client /token/refresh 404 Fallback

    func testAPIClientRefreshJoinTokenFallsBackToTokenOn404AndDecodesServerTime() async throws {
        var paths: [String] = []
        DualPlaneStubURLProtocol.handler = { [self] request in
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("/token/refresh") {
                let err = #"{"error":{"code":"not_found","message":"route not found"}}"#
                return (makeHTTPResponse(for: request, status: 404), Data(err.utf8))
            }
            let ok = """
            {
              "url": "wss://livekit.example.com",
              "token": "refreshed-jwt-token",
              "channel_id": "team-a",
              "room_name": "mumbo-team-a",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2099-01-01T01:00:00Z",
              "server_time": "2099-01-01T00:00:00Z"
            }
            """
            return (makeHTTPResponse(for: request, status: 200), Data(ok.utf8))
        }

        let client = makeStubClient()
        let resp = try await client.refreshJoinToken(
            channelID: "team-a",
            request: JoinTokenRequest(identity: "alice", displayName: "Alice")
        )
        XCTAssertEqual(paths, ["/api/v1/channels/team-a/token/refresh", "/api/v1/channels/team-a/token"])
        XCTAssertEqual(resp.token, "refreshed-jwt-token")
        XCTAssertEqual(resp.serverTime, "2099-01-01T00:00:00Z")
    }

    // MARK: - Controller Integration Tests (Offline)

    @MainActor
    func testControlPlaneDegradationDoesNotTearDownActiveVoiceCall() async throws {
        let clock = TestClock()
        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            transport: transport,
            nowProvider: { clock.now() },
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        let ctrlGen = controller.beginControlStreamGeneration()
        controller.updateControlPlaneState(.connected, generation: ctrlGen)
        try await controller.connect(using: makeJoinToken())
        XCTAssertTrue(controller.isFullyConnected)
        XCTAssertTrue(controller.isVoiceActive)
        let disconnectsBefore = transport.disconnectCallCount

        // Control plane drops/reconnects (Split-Brain A) -> voice media stays active!
        controller.updateControlPlaneState(.reconnecting(attempt: 1, nextRetryAt: clock.now().addingTimeInterval(5)), generation: ctrlGen)
        XCTAssertTrue(controller.isVoiceActive)
        XCTAssertFalse(controller.isFullyConnected)
        XCTAssertEqual(controller.mediaPlaneState, .connected)
        XCTAssertEqual(controller.connectionHealth.splitBrainLabel, "control_down_media_active")
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)

        // Stale control stream generation cannot overwrite current state.
        let ctrlGen2 = controller.beginControlStreamGeneration()
        XCTAssertFalse(controller.updateControlPlaneState(.disconnected, generation: ctrlGen))
        XCTAssertEqual(controller.controlPlaneState, .reconnecting(attempt: 1, nextRetryAt: clock.now().addingTimeInterval(5)))
        XCTAssertTrue(controller.updateControlPlaneState(.connected, generation: ctrlGen2))
        XCTAssertTrue(controller.isFullyConnected)

        // Secret redaction check.
        let snapshotText = controller.stateSnapshotJSON().prettyJSONString()
        XCTAssertFalse(snapshotText.contains("jwt-secret-placeholder-12345"))
        for ev in controller.eventLog {
            XCTAssertFalse(ev.summary.contains("jwt-secret-placeholder-12345"))
        }
        await controller.disconnect()
    }

    @MainActor
    func testSDKReconnectingSuppressesConcurrentAppReconnect() async throws {
        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            transport: transport,
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        try await controller.connect(using: makeJoinToken())
        let connectsBefore = transport.connectCallCount
        let disconnectsBefore = transport.disconnectCallCount

        XCTAssertTrue(transport.simulateSDKReconnecting())
        XCTAssertEqual(controller.mediaPlaneState, .sdkReconnecting)
        XCTAssertTrue(controller.isVoiceActive)
        XCTAssertEqual(transport.connectCallCount, connectsBefore)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)

        XCTAssertTrue(transport.simulateSDKReconnected())
        XCTAssertEqual(controller.mediaPlaneState, .connected)
        XCTAssertEqual(transport.connectCallCount, connectsBefore)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)
        await controller.disconnect()
    }

    @MainActor
    func testExpiredTokenRefreshRecoversAndRestoresMuteAndDeafenIntent() async throws {
        var refreshCalls = 0
        DualPlaneStubURLProtocol.handler = { [self] request in
            if request.url!.path.hasSuffix("/token/refresh") {
                refreshCalls += 1
                let err = #"{"error":{"code":"not_found","message":"missing"}}"#
                return (makeHTTPResponse(for: request, status: 404), Data(err.utf8))
            }
            let ok = """
            {
              "url": "wss://livekit.example.com",
              "token": "fresh-jwt-after-expiry-999",
              "channel_id": "team-a",
              "room_name": "mumbo-team-a",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2099-01-01T02:00:00Z"
            }
            """
            return (makeHTTPResponse(for: request, status: 200), Data(ok.utf8))
        }

        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        try await controller.connect(using: makeJoinToken(token: "expired-jwt-111"))
        try await controller.setMuted(true)
        XCTAssertTrue(transport.isMuted)

        transport.simulateDisconnect(reason: .tokenExpiredOrRevoked)

        for _ in 0..<100 {
            if controller.mediaPlaneState == .connected && transport.lastJoinToken?.token == "fresh-jwt-after-expiry-999" {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(controller.mediaPlaneState, .connected)
        XCTAssertEqual(transport.lastJoinToken?.token, "fresh-jwt-after-expiry-999")
        XCTAssertTrue(transport.isMuted, "Must preserve user's muted intent across reconnect")
        XCTAssertFalse(controller.stateSnapshotJSON().prettyJSONString().contains("fresh-jwt-after-expiry-999"))
        await controller.disconnect()
    }

    @MainActor
    func testTerminalDisconnectStopsReconnectAndSurfacesNotice() async throws {
        let clock = TestClock()
        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            nowProvider: { clock.now() },
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        var notices: [(String, MumboToastType, Bool)] = []
        controller.onNotice = { msg, type, bypass in
            notices.append((msg, type, bypass))
        }

        let terminalReasons: [MumboDisconnectReason] = [.kicked, .channelFull, .duplicateIdentityRejected]
        for reason in terminalReasons {
            try await controller.connect(using: makeJoinToken())
            let connectsBefore = transport.connectCallCount
            transport.simulateDisconnect(reason: reason)
            try? await Task.sleep(for: .milliseconds(10))

            XCTAssertEqual(controller.mediaPlaneState, .disconnected)
            XCTAssertEqual(transport.connectCallCount, connectsBefore)
            XCTAssertEqual(notices.last?.0, reason.userFacingMessage)
            XCTAssertEqual(notices.last?.1, .error)
            XCTAssertEqual(notices.last?.2, true)
        }
        await controller.disconnect()
    }

    @MainActor
    func testDeletedChannelOnTokenRefreshFallsBackToRoot() async throws {
        DualPlaneStubURLProtocol.handler = { [self] request in
            if request.url!.path.contains("/team-deleted/") {
                let err = #"{"error":{"code":"not_found","message":"channel deleted"}}"#
                return (makeHTTPResponse(for: request, status: 404), Data(err.utf8))
            }
            let ok = """
            {
              "url": "wss://livekit.example.com",
              "token": "root-fallback-jwt",
              "channel_id": "root",
              "room_name": "mumbo-root",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2099-01-01T02:00:00Z"
            }
            """
            return (makeHTTPResponse(for: request, status: 200), Data(ok.utf8))
        }

        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        try await controller.connect(using: makeJoinToken(channelID: "team-deleted", roomName: "mumbo-team-deleted"))
        transport.simulateDisconnect(reason: .tokenExpiredOrRevoked)

        for _ in 0..<100 {
            if controller.mediaPlaneState == .connected && controller.selectedChannelID == "root" {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(controller.selectedChannelID, "root")
        XCTAssertEqual(controller.mediaPlaneState, .connected)
        XCTAssertTrue(controller.lastNotice?.contains("root") ?? false)
        await controller.disconnect()
    }

    @MainActor
    func testStaleTokenRefreshAndNetworkPathRecovery() async throws {
        let clock = TestClock()
        let transport = MockVoiceTransport()
        let refreshEntered = AsyncStream<Void>.makeStream()
        let releaseStaleRefresh = AsyncStream<Void>.makeStream()

        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            nowProvider: { clock.now() },
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) },
            tokenRefreshProvider: { _, channelID, req in
                refreshEntered.continuation.yield()
                for await _ in releaseStaleRefresh.stream { break }
                return JoinTokenResponse(
                    url: "wss://livekit.example.com",
                    token: "stale-refresh-token",
                    channelID: channelID,
                    roomName: "mumbo-stale",
                    identity: req.identity,
                    displayName: req.displayName,
                    expiresAt: "2099-01-01T02:00:00Z"
                )
            }
        )

        // Start a connection and trigger token refresh that blocks mid-flight.
        try await controller.connect(using: makeJoinToken(channelID: "old-ch", roomName: "mumbo-old"))
        transport.simulateDisconnect(reason: .tokenExpiredOrRevoked)
        for await _ in refreshEntered.stream { break }

        // User switches to a brand-new channel before stale refresh completes.
        try await controller.connect(using: makeJoinToken(channelID: "new-ch", roomName: "mumbo-new", token: "new-active-jwt"))
        releaseStaleRefresh.continuation.yield()
        try? await Task.sleep(for: .milliseconds(20))

        // Stale refresh must NOT overwrite the active new connection.
        XCTAssertEqual(controller.selectedChannelID, "new-ch")
        XCTAssertEqual(transport.lastJoinToken?.token, "new-active-jwt")
        XCTAssertEqual(controller.mediaPlaneState, .connected)

        // Network transition while connected (Wi-Fi <-> cellular) never disconnects.
        let disconnectsBefore = transport.disconnectCallCount
        controller.handleNetworkPathChanged(isAvailable: true)
        XCTAssertEqual(controller.mediaPlaneState, .connected)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)
        refreshEntered.continuation.finish()
        releaseStaleRefresh.continuation.finish()
        await controller.disconnect()
    }

    @MainActor
    func testSessionStoreSSE503KeepsVoiceMediaConnected() async throws {
        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z")
        DualPlaneStubURLProtocol.handler = { [self] request in
            let path = request.url!.path
            if path == "/api/v1/server" {
                let body = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            if path == "/api/v1/channels" {
                let body = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            if path == "/api/v1/presence" {
                return (makeHTTPResponse(for: request, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path == "/api/v1/channels/root/token" {
                let body = #"{"url":"ws://localhost:7880","token":"store-jwt","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2099-01-01T00:00:00Z"}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            return (makeHTTPResponse(for: request, status: 503), Data(#"{"error":{"code":"unavailable","message":"sse down"}}"#.utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DualPlaneStubURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = MockVoiceTransport()

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            bookmarksStorageKey: "bm.\(UUID().uuidString)",
            recentServersStorageKey: "rec.\(UUID().uuidString)",
            presencePollInterval: .seconds(60),
            eventReconnectPolicy: MumboReconnectPolicy(baseDelaySeconds: 10.0, multiplier: 1.0, maxDelaySeconds: 10.0, maxAttempts: 5, jitterFraction: 0.0),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: MumboAPIError.httpError(statusCode: 503, code: "unavailable", message: "SSE 503"))
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        await store.connect(
            to: MumboServerBookmark(name: "Test", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )
        await store.joinChannel(rootChannel)

        for _ in 0..<100 {
            if case .reconnecting = store.controlPlaneState { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        // Control plane is reconnecting after HTTP 503, but voice media stays connected!
        if case .reconnecting = store.controlPlaneState {
            // expected
        } else {
            XCTFail("Expected controlPlaneState == .reconnecting, got \(store.controlPlaneState)")
        }
        XCTAssertEqual(store.mediaPlaneState, .connected)
        XCTAssertTrue(store.isVoiceActive)
        XCTAssertFalse(store.isFullyConnected)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(store.connectionHealth.splitBrainLabel, "control_down_media_active")

        await store.disconnectFromServer()
        XCTAssertEqual(store.controlPlaneState, .disconnected)
        XCTAssertEqual(store.mediaPlaneState, .disconnected)
    }

    @MainActor
    func testRefreshSucceedsButReconnectFailsSchedulesBackoffInsteadOfStuckDisconnected() async throws {
        final class SleepRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Duration] = []
            func append(_ d: Duration) { lock.withLock { values.append(d) } }
            func contains(_ d: Duration) -> Bool { lock.withLock { values.contains(d) } }
        }
        let transport = MockVoiceTransport()
        let clock = TestClock()
        let sleeps = SleepRecorder()
        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            nowProvider: { clock.now() },
            sleepProvider: { duration in
                sleeps.append(duration)
                try await Task.sleep(for: .seconds(3600))
            },
            jitterProvider: { 0.5 },
            tokenRefreshProvider: { _, channelID, req in
                JoinTokenResponse(
                    url: "wss://livekit.example.com",
                    token: "refreshed-ok-but-sfu-down",
                    channelID: channelID,
                    roomName: "mumbo-\(channelID)",
                    identity: req.identity,
                    displayName: req.displayName,
                    expiresAt: "2099-01-01T02:00:00Z"
                )
            }
        )

        try await controller.connect(using: makeJoinToken())
        transport.nextConnectError = MumboAPIError.httpError(statusCode: 503, code: "unavailable", message: "SFU down")
        transport.simulateDisconnect(reason: .tokenExpiredOrRevoked)

        for _ in 0..<100 {
            if case .reconnecting = controller.mediaPlaneState { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        if case let .reconnecting(attempt, _) = controller.mediaPlaneState {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("Expected mediaPlaneState == .reconnecting(attempt: 1, ...), got \(controller.mediaPlaneState)")
        }
        XCTAssertNotNil(controller.restoreTarget)
        XCTAssertTrue(sleeps.contains(.milliseconds(5000)))
        await controller.disconnect()
    }

    @MainActor
    func testChannelFull403DoesNotFallBackToRoot() async throws {
        final class PathRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var paths: [String] = []
            func append(_ path: String) { lock.withLock { paths.append(path) } }
            func containsSubstring(_ sub: String) -> Bool { lock.withLock { paths.contains { $0.contains(sub) } } }
        }
        let requestedPaths = PathRecorder()
        DualPlaneStubURLProtocol.handler = { [self] request in
            requestedPaths.append(request.url!.path)
            let err = #"{"error":{"code":"channel_full","message":"channel is full"}}"#
            return (makeHTTPResponse(for: request, status: 403), Data(err.utf8))
        }

        let transport = MockVoiceTransport()
        let controller = MumboSessionController(
            apiClient: makeStubClient(),
            transport: transport,
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        try await controller.connect(using: makeJoinToken(channelID: "team-full", roomName: "mumbo-team-full"))
        transport.simulateDisconnect(reason: .tokenExpiredOrRevoked)

        for _ in 0..<100 {
            if controller.mediaPlaneState == .disconnected && controller.lastNotice == MumboDisconnectReason.channelFull.userFacingMessage {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(controller.mediaPlaneState, .disconnected)
        XCTAssertEqual(controller.lastNotice, MumboDisconnectReason.channelFull.userFacingMessage)
        XCTAssertFalse(requestedPaths.containsSubstring("/root/"), "403 channel_full must not fall back to root")
        XCTAssertNil(controller.restoreTarget)
        await controller.disconnect()
    }

    @MainActor
    func testSessionStoreSSE404ExitsConnectingCleanlyWithoutDroppingVoice() async throws {
        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z")
        DualPlaneStubURLProtocol.handler = { [self] request in
            let path = request.url!.path
            if path == "/api/v1/server" {
                let body = #"{"name":"Legacy","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            if path == "/api/v1/channels" {
                let body = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            if path == "/api/v1/presence" {
                return (makeHTTPResponse(for: request, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path == "/api/v1/channels/root/token" {
                let body = #"{"url":"ws://localhost:7880","token":"legacy-jwt","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2099-01-01T00:00:00Z"}"#
                return (makeHTTPResponse(for: request, status: 200), Data(body.utf8))
            }
            return (makeHTTPResponse(for: request, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DualPlaneStubURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = MockVoiceTransport()

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            bookmarksStorageKey: "bm404.\(UUID().uuidString)",
            recentServersStorageKey: "rec404.\(UUID().uuidString)",
            presencePollInterval: .seconds(60),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: MumboAPIError.httpError(statusCode: 404, code: "not_found", message: "no sse"))
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        await store.connect(
            to: MumboServerBookmark(name: "Legacy", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )
        await store.joinChannel(rootChannel)

        for _ in 0..<100 {
            if store.controlPlaneState != .connecting { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(store.controlPlaneState, .disconnected)
        XCTAssertEqual(store.mediaPlaneState, .connected)
        XCTAssertTrue(store.isVoiceActive)
        XCTAssertEqual(store.activeChannelID, "root")
        await store.disconnectFromServer()
    }
}
