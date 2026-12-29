import Foundation
import XCTest
@testable import MumboCore

private final class TerminationCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    var syncCleanupCount = 0
    var asyncTeardownCount = 0
    var replyCount = 0
    var forceExitCount = 0
    var replyWasOnMainThread: Bool?
    var forceExitWasOnMainThread: Bool?

    func recordSyncCleanup() {
        lock.lock()
        syncCleanupCount += 1
        lock.unlock()
    }

    func recordAsyncTeardown() {
        lock.lock()
        asyncTeardownCount += 1
        lock.unlock()
    }

    func recordReply(isMainThread: Bool) {
        lock.lock()
        replyCount += 1
        replyWasOnMainThread = isMainThread
        lock.unlock()
    }

    func recordForceExit(isMainThread: Bool) {
        lock.lock()
        forceExitCount += 1
        forceExitWasOnMainThread = isMainThread
        lock.unlock()
    }

    func snapshot() -> (sync: Int, async: Int, reply: Int, forceExit: Int, replyOnMain: Bool?, forceExitOnMain: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        return (syncCleanupCount, asyncTeardownCount, replyCount, forceExitCount, replyWasOnMainThread, forceExitWasOnMainThread)
    }
}

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if released {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

@MainActor
private final class MockTerminationTTSSink: TTSSpeechSink {
    private(set) var spoken: [TTSUtterance] = []
    private(set) var stopCount = 0

    func speak(_ utterance: TTSUtterance, sessionState: TTSAudioSessionState) {
        spoken.append(utterance)
    }

    func stopSpeaking() {
        stopCount += 1
    }
}

private final class TerminationStubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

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

private final class TerminationLoopbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var deletedSessionIDs: [String] = []

    func record(_ request: URLRequest) {
        let method = request.httpMethod ?? ""
        let path = request.url?.path ?? ""
        if method == "DELETE", path.hasPrefix("/api/v1/loopback/session/") {
            lock.lock()
            deletedSessionIDs.append(String(path.dropFirst("/api/v1/loopback/session/".count)))
            lock.unlock()
        }
    }

    func snapshotDeleted() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return deletedSessionIDs
    }
}

final class MacTerminationCoordinatorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.mac-termination.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        TerminationStubURLProtocol.handler = nil
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - MumboMacTerminationCoordinator Tests

    func testDisconnectedPathReturnsTerminateNowWithoutTimersOrTeardown() async {
        let box = TerminationCounterBox()
        let coordinator = MumboMacTerminationCoordinator(
            runSyncCleanup: { box.recordSyncCleanup() },
            runAsyncTeardown: { box.recordAsyncTeardown() },
            replyToTerminate: { box.recordReply(isMainThread: Thread.isMainThread) },
            forceExit: { box.recordForceExit(isMainThread: Thread.isMainThread) },
            softTimeout: 0.03,
            hardTimeout: 0.08,
            watchdogQueue: DispatchQueue(label: "com.mumbo.test.termination.disconnected")
        )

        let first = coordinator.handleShouldTerminate(needsTeardown: false)
        let second = coordinator.handleShouldTerminate(needsTeardown: true)
        XCTAssertEqual(first, .terminateNow)
        XCTAssertEqual(second, .terminateNow)
        XCTAssertFalse(coordinator.isTerminationInProgress)

        try? await Task.sleep(nanoseconds: 140_000_000)

        let snap = box.snapshot()
        XCTAssertEqual(snap.sync, 1)
        XCTAssertEqual(snap.async, 0)
        XCTAssertEqual(snap.reply, 0)
        XCTAssertEqual(snap.forceExit, 0)
    }

    func testFastAsyncTeardownCancelsSoftTimerAndMarkWillTerminateCancelsHardTimer() async {
        let box = TerminationCounterBox()
        let replied = expectation(description: "replyToTerminate invoked once on fast teardown")
        let queue = DispatchQueue(label: "com.mumbo.test.termination.fast")

        let coordinator = MumboMacTerminationCoordinator(
            runSyncCleanup: { box.recordSyncCleanup() },
            runAsyncTeardown: {
                box.recordAsyncTeardown()
                try? await Task.sleep(nanoseconds: 10_000_000)
            },
            replyToTerminate: {
                box.recordReply(isMainThread: Thread.isMainThread)
                replied.fulfill()
            },
            forceExit: {
                box.recordForceExit(isMainThread: Thread.isMainThread)
            },
            softTimeout: 0.15,
            hardTimeout: 0.25,
            watchdogQueue: queue
        )

        XCTAssertEqual(coordinator.handleShouldTerminate(needsTeardown: true), .terminateLater)
        XCTAssertTrue(coordinator.isTerminationInProgress)

        await fulfillment(of: [replied], timeout: 1.0)
        XCTAssertFalse(coordinator.isTerminationInProgress)
        coordinator.markWillTerminate()

        try? await Task.sleep(nanoseconds: 320_000_000)

        let snap = box.snapshot()
        XCTAssertEqual(snap.sync, 1)
        XCTAssertEqual(snap.async, 1)
        XCTAssertEqual(snap.reply, 1)
        XCTAssertEqual(snap.forceExit, 0)
    }

    func testHungAsyncTeardownFiresSoftReplyOffMainThreadAndSkipsHardExitAfterWillTerminate() async {
        let box = TerminationCounterBox()
        let gate = ContinuationGate()
        let replied = expectation(description: "soft deadline fires off main thread")
        let queue = DispatchQueue(label: "com.mumbo.test.termination.hung")

        let coordinator = MumboMacTerminationCoordinator(
            runSyncCleanup: { box.recordSyncCleanup() },
            runAsyncTeardown: {
                box.recordAsyncTeardown()
                await gate.wait()
            },
            replyToTerminate: {
                box.recordReply(isMainThread: Thread.isMainThread)
                replied.fulfill()
            },
            forceExit: {
                box.recordForceExit(isMainThread: Thread.isMainThread)
            },
            softTimeout: 0.05,
            hardTimeout: 0.25,
            watchdogQueue: queue
        )

        XCTAssertEqual(coordinator.handleShouldTerminate(needsTeardown: true), .terminateLater)
        await fulfillment(of: [replied], timeout: 1.0)

        coordinator.markWillTerminate()
        gate.release()

        try? await Task.sleep(nanoseconds: 300_000_000)

        let snap = box.snapshot()
        XCTAssertEqual(snap.sync, 1)
        XCTAssertEqual(snap.async, 1)
        XCTAssertEqual(snap.reply, 1)
        XCTAssertEqual(snap.replyOnMain, false)
        XCTAssertEqual(snap.forceExit, 0)
    }

    func testDeadlockedShutdownFiresHardForceExitOnWatchdogQueue() async {
        let box = TerminationCounterBox()
        let gate = ContinuationGate()
        let replied = expectation(description: "soft reply fires first")
        let forceExited = expectation(description: "hard forceExit fires on watchdog queue")
        let queue = DispatchQueue(label: "com.mumbo.test.termination.deadlock")

        let coordinator = MumboMacTerminationCoordinator(
            runSyncCleanup: { box.recordSyncCleanup() },
            runAsyncTeardown: {
                box.recordAsyncTeardown()
                await gate.wait()
            },
            replyToTerminate: {
                box.recordReply(isMainThread: Thread.isMainThread)
                replied.fulfill()
            },
            forceExit: {
                box.recordForceExit(isMainThread: Thread.isMainThread)
                forceExited.fulfill()
            },
            softTimeout: 0.04,
            hardTimeout: 0.12,
            watchdogQueue: queue
        )

        XCTAssertEqual(coordinator.handleShouldTerminate(needsTeardown: true), .terminateLater)
        await fulfillment(of: [replied, forceExited], timeout: 1.0)
        gate.release()

        try? await Task.sleep(nanoseconds: 50_000_000)

        let snap = box.snapshot()
        XCTAssertEqual(snap.sync, 1)
        XCTAssertEqual(snap.async, 1)
        XCTAssertEqual(snap.reply, 1)
        XCTAssertEqual(snap.replyOnMain, false)
        XCTAssertEqual(snap.forceExit, 1)
        XCTAssertEqual(snap.forceExitOnMain, false)
    }

    func testReentrantAndConcurrentTriggersAreStrictlyIdempotent() async {
        let box = TerminationCounterBox()
        let gate = ContinuationGate()
        let replied = expectation(description: "single reply")
        let queue = DispatchQueue(label: "com.mumbo.test.termination.reentrant")

        var coordinatorRef: MumboMacTerminationCoordinator?
        let coordinator = MumboMacTerminationCoordinator(
            runSyncCleanup: {
                box.recordSyncCleanup()
                // Simulate re-entrant window close / Cmd-Q arriving during sync cleanup.
                let nested = coordinatorRef?.handleShouldTerminate(needsTeardown: true)
                XCTAssertEqual(nested, .terminateLater)
            },
            runAsyncTeardown: {
                box.recordAsyncTeardown()
                await gate.wait()
            },
            replyToTerminate: {
                box.recordReply(isMainThread: Thread.isMainThread)
                replied.fulfill()
            },
            forceExit: {
                box.recordForceExit(isMainThread: Thread.isMainThread)
            },
            softTimeout: 0.06,
            hardTimeout: 0.25,
            watchdogQueue: queue
        )
        coordinatorRef = coordinator

        let decisions = await withTaskGroup(of: MumboTerminationDecision.self, returning: [MumboTerminationDecision].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    coordinator.handleShouldTerminate(needsTeardown: true)
                }
            }
            var collected: [MumboTerminationDecision] = []
            for await decision in group {
                collected.append(decision)
            }
            return collected
        }

        XCTAssertEqual(decisions.count, 8)
        XCTAssertTrue(decisions.allSatisfy { $0 == .terminateLater })

        await fulfillment(of: [replied], timeout: 1.0)
        XCTAssertEqual(coordinator.handleShouldTerminate(needsTeardown: true), .terminateNow)
        XCTAssertEqual(coordinator.handleShouldTerminate(needsTeardown: false), .terminateNow)

        coordinator.markWillTerminate()
        gate.release()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let snap = box.snapshot()
        XCTAssertEqual(snap.sync, 1)
        XCTAssertEqual(snap.async, 1)
        XCTAssertEqual(snap.reply, 1)
        XCTAssertEqual(snap.forceExit, 0)
    }

    // MARK: - MumboSessionStore Silent Termination Tests

    @MainActor
    func testHandleApplicationWillTerminateIsSilentAndStopsAllMonitorsAndSessions() async throws {
        let recorder = TerminationLoopbackRecorder()
        let eventStreamGate = ContinuationGate()
        TerminationStubURLProtocol.handler = { request in
            recorder.record(request)
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func json(_ status: Int, _ object: Any) -> (HTTPURLResponse, Data) {
                let data = try! JSONSerialization.data(withJSONObject: object)
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, data)
            }

            if method == "GET" && path == "/healthz" {
                return json(200, ["status": "ok"])
            }
            if method == "GET" && path == "/api/v1/server" {
                return json(200, [
                    "server_id": "srv-term-971",
                    "name": "Termination Test Server",
                    "version": "0.1.0",
                    "protocol_version": "1",
                    "livekit_url": "ws://127.0.0.1:7880",
                    "root_channel_id": "root",
                    "channel_count": 1,
                    "server_loopback_enabled": true
                ])
            }
            if method == "GET" && path == "/api/v1/channels" {
                return json(200, [
                    "channels": [
                        [
                            "id": "root",
                            "name": "Root",
                            "description": "Default",
                            "position": 0,
                            "max_users": 0,
                            "audio_profile": "voice",
                            "room_name": "mumbo-root",
                            "created_at": "2026-12-29T00:00:00Z"
                        ]
                    ]
                ])
            }
            if method == "GET" && path == "/api/v1/presence" {
                return json(200, ["participants": []])
            }
            if method == "POST" && path == "/api/v1/channels/root/token" {
                return json(200, [
                    "url": "ws://127.0.0.1:7880",
                    "token": "join-jwt-term-971",
                    "channel_id": "root",
                    "room_name": "mumbo-root",
                    "identity": "alice",
                    "display_name": "Alice",
                    "audio_profile": "voice",
                    "expires_at": "2026-12-30T00:00:00Z"
                ])
            }
            if method == "POST" && path == "/api/v1/channels/root/live/whip" {
                return json(201, [
                    "ingress_id": "IN_term971",
                    "channel_id": "root",
                    "room_name": "mumbo-root",
                    "participant_identity": "whip-term971",
                    "owner_identity": "alice",
                    "title": "Term Test Stream",
                    "preset": "bypass",
                    "enable_transcoding": false,
                    "whip_url": "https://whip.demo.local/w",
                    "stream_key": "whip_sk_terminate_secret_971",
                    "has_stream_key": true,
                    "status": "pending",
                    "created_at": "2026-12-29T00:00:00Z",
                    "idle_expires_at": "2026-12-29T00:15:00Z"
                ])
            }
            if method == "GET" && path == "/api/v1/channels/root/live" {
                return json(200, ["streams": []])
            }
            if method == "POST" && path == "/api/v1/loopback/session" {
                return json(201, [
                    "session_id": "lb-term-001",
                    "room_name": "mumbo-lb-term",
                    "url": "ws://127.0.0.1:7880",
                    "audio_profile": "music_hifi",
                    "publisher_identity": "alice-lb-pub",
                    "subscriber_identity": "alice-lb-sub",
                    "publisher_token": "pub-token-term",
                    "subscriber_token": "sub-token-term",
                    "token_ttl_seconds": 300,
                    "expires_at": "2026-12-30T00:05:00Z"
                ])
            }
            if method == "DELETE" && path.hasPrefix("/api/v1/loopback/session/") {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return json(404, ["error": ["code": "not_found", "message": "unexpected \(method) \(path)"]])
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TerminationStubURLProtocol.self]
        let client = MumboAPIClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            session: URLSession(configuration: config)
        )

        let transport = MockVoiceTransport()
        let ttsSink = MockTerminationTTSSink()
        let ttsAnnouncer = TTSAnnouncer(
            configuration: TTSConfiguration(
                isEnabled: true,
                enabledEvents: Set(TTSEvent.allCases),
                minIntervalSeconds: 0,
                perEventCooldownSeconds: 0,
                maxQueuedUtterances: 16
            ),
            sink: ttsSink,
            sessionStateProvider: {
                TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true)
            }
        )
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: transport,
            ttsAnnouncer: ttsAnnouncer,
            userDefaults: defaults,
            preferences: prefs,
            presencePollInterval: .seconds(3600),
            serverLatencyPollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    let waiter = Task {
                        await eventStreamGate.wait()
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in
                        waiter.cancel()
                        eventStreamGate.release()
                    }
                }
            },
            apiClientFactory: { _ in client }
        )

        store.setApplicationActive(true)
        store.startNetworkPathMonitoring()

        let bookmark = MumboServerBookmark(
            name: "Term Lab",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        let rootChannel = try XCTUnwrap(store.channels.first(where: { $0.id == "root" }))
        await store.joinChannel(rootChannel, isUserInitiated: true)

        // Seed a remote participant so a late media delta during disconnect would announce userLeftChannel
        // if presence tracking state were not cleared before the first await.
        transport.participants = [
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isSelf: false
            )
        ]

        let whipStarted = await store.startWhipIngress(title: "Term Test Stream", preset: .bypass)
        XCTAssertTrue(whipStarted)
        XCTAssertTrue(store.activeWhipSession?.hasLiveSecret == true)

        await store.setLoopbackMode(.server)
        XCTAssertEqual(store.loopbackMode, .server)
        XCTAssertEqual(store.activeLoopbackSessionID, "lb-term-001")

        XCTAssertTrue(store.isEventStreamActive)
        XCTAssertTrue(store.isPresencePollingActive)
        XCTAssertTrue(store.isServerLatencyPollingActive)
        XCTAssertTrue(store.isLoopbackTelemetryPollingActive)
        #if canImport(Network)
        XCTAssertTrue(store.isNetworkPathMonitoringActive)
        #endif

        // Reset baseline after normal connect/join announcements so we strictly assert shutdown silence.
        let spokenBeforeTerminate = ttsSink.spoken.count
        let stopCountBeforeTerminate = ttsSink.stopCount
        store.toast = nil

        await store.handleApplicationWillTerminate()

        XCTAssertGreaterThanOrEqual(transport.disconnectCallCount, 1)
        XCTAssertGreaterThanOrEqual(ttsSink.stopCount, stopCountBeforeTerminate + 1)
        XCTAssertEqual(ttsSink.spoken.count, spokenBeforeTerminate, "Shutdown must emit zero TTS utterances")
        XCTAssertNil(store.toast, "Shutdown must emit zero toasts")
        XCTAssertFalse(store.isEventStreamActive)
        XCTAssertFalse(store.isPresencePollingActive)
        XCTAssertFalse(store.isServerLatencyPollingActive)
        XCTAssertFalse(store.isLoopbackTelemetryPollingActive)
        #if canImport(Network)
        XCTAssertFalse(store.isNetworkPathMonitoringActive)
        #endif
        XCTAssertNil(store.activeWhipSession)
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertEqual(recorder.snapshotDeleted(), ["lb-term-001"])
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertFalse(store.isVoiceActive)
        XCTAssertNil(store.activeChannelID)
        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertEqual(store.connectionState, .disconnected)
        XCTAssertEqual(store.controlPlaneState, .disconnected)
        XCTAssertEqual(store.mediaPlaneState, .disconnected)
    }
}
