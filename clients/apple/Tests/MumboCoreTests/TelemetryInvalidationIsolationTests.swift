import Combine
import Foundation
import XCTest
@testable import MumboCore

final class TelemetryInvalidationIsolationTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suiteName = "mumbo.telemetry.isolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @MainActor
    func testThirtyHzTelemetryBurstsTriggerZeroSessionStoreInvalidations() async throws {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt-telemetry-test",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-26T00:00:00Z"
        )
        try await transport.connect(using: join)
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                isSelf: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isSelf: false
            )
        ]

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var telemetryEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.audioTelemetry.objectWillChange
            .sink { telemetryEmissions += 1 }
            .store(in: &cancellables)

        // Simulate 2 seconds of ~30 Hz metering & speaking updates (60 ticks).
        for tick in 1...60 {
            let level = Float(tick % 10) * 0.09 + 0.05
            transport.localAudioLevel = level
            transport.localInputMonitorLevel = min(1.0, level + 0.04)
            transport.loopbackAudioLevel = max(0.0, level - 0.02)
            transport.participants = [
                MumboParticipant(
                    id: "alice",
                    displayName: "Alice",
                    channelID: "root",
                    talkingState: tick.isMultiple(of: 2) ? .talking : .passive,
                    isSelf: true,
                    audioLevel: level
                ),
                MumboParticipant(
                    id: "bob",
                    displayName: "Bob",
                    channelID: "root",
                    talkingState: tick.isMultiple(of: 3) ? .talking : .passive,
                    isSelf: false,
                    audioLevel: level * 0.8
                )
            ]
        }

        XCTAssertEqual(rootInvalidations, 0, "30 Hz telemetry ticks must trigger zero MumboSessionStore.objectWillChange emissions")
        XCTAssertGreaterThan(telemetryEmissions, 0, "Leaf MumboAudioTelemetryStore must emit updates for meter consumers")

        // Backward-compatible forwarding APIs on MumboSessionStore must remain live.
        let expectedLocal: Float = Float(60 % 10) * 0.09 + 0.05
        XCTAssertEqual(store.localAudioLevel, expectedLocal, accuracy: 0.0001)
        XCTAssertEqual(store.localInputMonitorLevel, min(1.0, expectedLocal + 0.04), accuracy: 0.0001)
        XCTAssertEqual(
            store.localInputMonitorDBFS,
            MumboAudioDSPHelpers.normalizedToDBFS(store.localInputMonitorLevel),
            accuracy: 0.001
        )
        XCTAssertTrue(store.audioTelemetry.isSpeaking("alice"))
        XCTAssertTrue(store.audioTelemetry.isSpeaking("bob"))
        XCTAssertEqual(store.audioTelemetry.audioLevel(for: "bob"), expectedLocal * 0.8, accuracy: 0.0001)

        // Structural participant changes MUST still emit MumboSessionStore.objectWillChange.
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                isMuted: true,
                isSelf: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isSelf: false
            )
        ]
        XCTAssertGreaterThan(rootInvalidations, 0, "Structural mute/roster changes must invalidate MumboSessionStore")
        XCTAssertEqual(store.liveParticipants.first(where: { $0.id == "alice" })?.isMuted, true)
    }

    @MainActor
    func testLoopbackTelemetryUpdatesIsolateFromSessionStore() {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var telemetryEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.audioTelemetry.objectWillChange
            .sink { telemetryEmissions += 1 }
            .store(in: &cancellables)

        let sample = MumboLoopbackTelemetry(
            rttMs: 18.5,
            jitterMs: 1.2,
            packetLossRatio: 0.0,
            audioCodec: "audio/opus",
            audioProfile: .musicHiFi,
            bitrateKbps: 96.0,
            connectionQuality: .excellent,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        store.audioTelemetry.updateLoopbackTelemetry(sample)
        store.audioTelemetry.updateLoopbackAudioLevel(0.42)

        XCTAssertEqual(rootInvalidations, 0)
        XCTAssertEqual(telemetryEmissions, 2)
        XCTAssertEqual(store.loopbackTelemetry, sample)
        XCTAssertEqual(store.loopbackAudioLevel, 0.42, accuracy: 0.0001)
    }

    @MainActor
    func testLatencyStoreIsolatesPingUpdatesFromSessionStore() {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var latencyEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.latencyStore.objectWillChange
            .sink { latencyEmissions += 1 }
            .store(in: &cancellables)

        let bookmarkID = UUID()
        let gen = store.latencyStore.beginPing(for: bookmarkID, urlKey: "https://example.mumbo.local")
        XCTAssertTrue(store.latencyStore.completePing(id: bookmarkID, generation: gen, latencyMs: 24, urlKey: "https://example.mumbo.local"))
        store.latencyStore.setServerLatencyMs(24)

        XCTAssertEqual(rootInvalidations, 0)
        XCTAssertGreaterThan(latencyEmissions, 0)
        XCTAssertEqual(store.serverLatencyMs, 24)
        XCTAssertEqual(store.latencyMs(for: bookmarkID), 24)
        XCTAssertEqual(store.activeServerLatencyTier, MumboLatencyTier.classify(latencyMs: 24))
    }

    func testBoundedLRUCacheHitMissPromotionAndEvictionInvariants() {
        var cache = MumboBoundedLRUCache<String, Int>(capacity: 3)
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.value(for: "missing"))
        XCTAssertEqual(cache.misses, 1)

        cache.setValue(1, for: "a")
        cache.setValue(2, for: "b")
        cache.setValue(3, for: "c")
        XCTAssertEqual(cache.count, 3)

        // Promote "a" so "b" becomes least-recently-used.
        XCTAssertEqual(cache.value(for: "a"), 1)
        XCTAssertEqual(cache.hits, 1)

        // Inserting "d" must evict "b", retaining "a", "c", "d".
        cache.setValue(4, for: "d")
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.evictions, 1)
        XCTAssertFalse(cache.contains("b"))
        XCTAssertTrue(cache.contains("a"))
        XCTAssertTrue(cache.contains("c"))
        XCTAssertTrue(cache.contains("d"))

        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
    }

    func testTimelinePolicySeparatesIOSLazyFromMacOSNonLazy() {
        XCTAssertTrue(MumboTimelinePolicy.usesLazyTimeline(isIOS: true))
        XCTAssertFalse(MumboTimelinePolicy.usesLazyTimeline(isIOS: false))
        XCTAssertTrue(MumboTimelinePolicy.dismissesKeyboardInteractively(isIOS: true))
        XCTAssertFalse(MumboTimelinePolicy.dismissesKeyboardInteractively(isIOS: false))

        #if os(iOS)
        XCTAssertTrue(MumboTimelinePolicy.currentPlatformUsesLazyTimeline)
        XCTAssertTrue(MumboTimelinePolicy.currentPlatformDismissesKeyboardInteractively)
        #else
        XCTAssertFalse(MumboTimelinePolicy.currentPlatformUsesLazyTimeline)
        XCTAssertFalse(MumboTimelinePolicy.currentPlatformDismissesKeyboardInteractively)
        #endif
    }

    private final class LatencyStubProtocol: URLProtocol, @unchecked Sendable {
        static var handler: ((URLRequest, LatencyStubProtocol) -> Void)?
        private let finishLock = NSLock()
        private var isFinished = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                complete(error: URLError(.badURL))
                return
            }
            handler(request, self)
        }

        override func stopLoading() {
            finishLock.lock()
            isFinished = true
            finishLock.unlock()
        }

        func complete(response: HTTPURLResponse, data: Data) {
            finishLock.lock()
            guard !isFinished else {
                finishLock.unlock()
                return
            }
            isFinished = true
            finishLock.unlock()
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        func complete(error: Error) {
            finishLock.lock()
            guard !isFinished else {
                finishLock.unlock()
                return
            }
            isFinished = true
            finishLock.unlock()
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private final class HealthPollTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        var maxConcurrent = 0
        var healthPaths: [String] = []
        var requests: [URLRequest] = []
        var blockHost: String?
        private var pendingBlocked: [(LatencyStubProtocol, HTTPURLResponse)] = []

        func setBlockHost(_ host: String?) {
            lock.lock()
            blockHost = host
            lock.unlock()
        }

        func blockedCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return pendingBlocked.count
        }

        func releaseAllBlocked() {
            lock.lock()
            let pending = pendingBlocked
            pendingBlocked.removeAll()
            blockHost = nil
            lock.unlock()
            for (proto, resp) in pending {
                lock.lock()
                active = max(0, active - 1)
                lock.unlock()
                proto.complete(response: resp, data: Data(#"{"status":"ok"}"#.utf8))
            }
        }

        func handleHealth(_ request: URLRequest, protocolInstance: LatencyStubProtocol) {
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            lock.lock()
            active += 1
            if active > maxConcurrent { maxConcurrent = active }
            healthPaths.append(request.url?.host ?? "")
            requests.append(request)
            let shouldBlock = (request.url?.host == blockHost)
            if shouldBlock {
                pendingBlocked.append((protocolInstance, resp))
                lock.unlock()
                return
            }
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { [weak self] in
                if let self {
                    self.lock.lock()
                    self.active = max(0, self.active - 1)
                    self.lock.unlock()
                }
                protocolInstance.complete(response: resp, data: Data(#"{"status":"ok"}"#.utf8))
            }
        }

        func count(forHost host: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return healthPaths.filter { $0 == host }.count
        }

        func lastRequest(forHost host: String) -> URLRequest? {
            lock.lock()
            defer { lock.unlock() }
            return requests.last(where: { $0.url?.host == host })
        }
    }

    private static func makeJSONResponse(for request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private static func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LatencyStubProtocol.self]
        return URLSession(configuration: config)
    }

    private static func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    @MainActor
    func testInChannelLatencyPollingIsolationLifecycleAndGenerationGuards() async throws {
        let defaults = makeDefaults()
        let tracker = HealthPollTracker()
        let session = Self.makeStubSession()
        defer {
            tracker.releaseAllBlocked()
            LatencyStubProtocol.handler = nil
        }

        let encoder = JSONEncoder()
        LatencyStubProtocol.handler = { req, proto in
            let path = req.url?.path ?? ""
            let host = req.url?.host ?? ""
            if path == "/healthz" {
                tracker.handleHealth(req, protocolInstance: proto)
                return
            }
            do {
                let data: Data
                if path == "/api/v1/server" {
                    let info = MumboServerInfo(
                        name: host,
                        version: "1.0.0",
                        protocolVersion: "1",
                        livekitURL: nil,
                        rootChannelID: "root",
                        channelCount: 1,
                        mcpEndpoint: nil,
                        serverID: host == "alpha.example.org" ? "srv-alpha" : "srv-beta"
                    )
                    data = try encoder.encode(info)
                } else if path == "/api/v1/channels" {
                    let root = MumboChannel(
                        id: "root",
                        parentID: nil,
                        name: "Root",
                        description: "",
                        position: 0,
                        maxUsers: 0,
                        temporary: false,
                        roomName: "mumbo-root",
                        createdAt: "2026-12-29T00:00:00Z"
                    )
                    data = try encoder.encode(["channels": [root]])
                } else if path == "/api/v1/presence" {
                    data = Data(#"{"participants":[]}"#.utf8)
                } else if path == "/api/v1/auth/logout" {
                    data = Data(#"{"status":"ok"}"#.utf8)
                } else {
                    data = Data("{}".utf8)
                }
                proto.complete(response: Self.makeJSONResponse(for: req), data: data)
            } catch {
                proto.complete(error: error)
            }
        }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            serverLatencyPollInterval: .milliseconds(15),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.onTermination = { _ in }
                }
            },
            apiClientFactory: { url in MumboAPIClient(baseURL: url, session: session) }
        )

        let bookmarkA = MumboServerBookmark(
            name: "Alpha",
            baseURLString: "https://alpha.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let bookmarkB = MumboServerBookmark(
            name: "Beta",
            baseURLString: "https://beta.example.org",
            identity: "alice",
            displayName: "Alice"
        )

        await store.connect(to: bookmarkA, autoJoinRoot: false)
        XCTAssertTrue(store.isServerLatencyPollingActive)

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var latencyInvalidations = 0
        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.latencyStore.objectWillChange
            .sink { latencyInvalidations += 1 }
            .store(in: &cancellables)

        let ticked = await Self.waitUntil { tracker.count(forHost: "alpha.example.org") >= 2 }
        XCTAssertTrue(ticked)
        XCTAssertEqual(tracker.maxConcurrent, 1, "In-channel /healthz loop must be serial wait-after-complete")
        XCTAssertEqual(rootInvalidations, 0, "1 Hz RTT ticks must trigger zero MumboSessionStore.objectWillChange emissions")
        XCTAssertGreaterThan(latencyInvalidations, 0, "Leaf MumboLatencyStore must emit RTT updates")

        // Verify legacy ping helpers also route through probeHealthz with no-cache & timeout.
        let manualPing = await store.pingLatency(baseURL: URL(string: "https://alpha.example.org")!)
        XCTAssertNotNil(manualPing)
        let alphaReq = try XCTUnwrap(tracker.lastRequest(forHost: "alpha.example.org"))
        XCTAssertEqual(alphaReq.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(alphaReq.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertEqual(alphaReq.timeoutInterval, 2.5, accuracy: 0.001)
        XCTAssertFalse(alphaReq.httpShouldHandleCookies)

        // Backgrounding cancels polling immediately (allow any already-dispatched tick to drain).
        store.setApplicationActive(false)
        XCTAssertFalse(store.isServerLatencyPollingActive)
        try await Task.sleep(for: .milliseconds(25))
        let countAfterPauseDrain = tracker.count(forHost: "alpha.example.org")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(tracker.count(forHost: "alpha.example.org"), countAfterPauseDrain)

        // Returning active restarts polling immediately.
        store.setApplicationActive(true)
        XCTAssertTrue(store.isServerLatencyPollingActive)
        let resumed = await Self.waitUntil { tracker.count(forHost: "alpha.example.org") > countAfterPauseDrain }
        XCTAssertTrue(resumed)

        // Server switch discards late in-flight response from Alpha without blocking Beta.
        tracker.setBlockHost("alpha.example.org")
        let entered = await Self.waitUntil { tracker.blockedCount() >= 1 }
        XCTAssertTrue(entered)

        await store.connect(to: bookmarkB, autoJoinRoot: false)
        let betaTicked = await Self.waitUntil { tracker.count(forHost: "beta.example.org") >= 1 }
        XCTAssertTrue(betaTicked)
        XCTAssertEqual(store.apiClient?.baseURL.host, "beta.example.org")
        XCTAssertNotNil(store.serverLatencyMs)
        tracker.releaseAllBlocked()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(store.apiClient?.baseURL.host, "beta.example.org")

        // Logout stops polling and clears latencyStore.
        await store.logoutAndClearCredentials()
        XCTAssertFalse(store.isServerLatencyPollingActive)
        XCTAssertNil(store.serverLatencyMs)

        // Disconnect path also guards against late in-flight responses.
        tracker.setBlockHost("alpha.example.org")
        await store.connect(to: bookmarkA, autoJoinRoot: false)
        let disconnectEntered = await Self.waitUntil { tracker.blockedCount() >= 1 }
        XCTAssertTrue(disconnectEntered)
        await store.disconnectFromServer()
        XCTAssertFalse(store.isServerLatencyPollingActive)
        XCTAssertNil(store.serverLatencyMs)
        tracker.releaseAllBlocked()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(store.serverLatencyMs, "Late /healthz response after disconnect must be discarded")
    }

    @MainActor
    func testChannelSwitchStoreIsolatesMilestonesAndSuppressesDuplicates() {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var switchEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.channelSwitchStore.objectWillChange
            .sink { switchEmissions += 1 }
            .store(in: &cancellables)

        let begin = ChannelSwitchTransition.begin(
            generation: 1,
            sourceChannelID: "root",
            targetChannelID: "lounge",
            targetChannelName: "Lounge",
            nowUptimeNs: 100
        )
        store.channelSwitchStore.update(begin)
        store.channelSwitchStore.update(begin) // Duplicate must be suppressed.

        let connecting = begin.advance(to: .connectingMedia, progress: 0.55, generation: 1)
        store.channelSwitchStore.update(connecting)
        store.channelSwitchStore.update(connecting) // Duplicate must be suppressed.

        let midpoint = connecting.advance(to: .connectingMedia, progress: 0.78, generation: 1)
        store.channelSwitchStore.update(midpoint)

        let failed = midpoint.fail(message: "Timeout", generation: 1)
        store.channelSwitchStore.update(failed)
        XCTAssertTrue(store.channelSwitchTransition.isFailed)

        store.dismissChannelSwitchFailure()
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        store.dismissChannelSwitchFailure() // Already idle; must be a no-op.

        XCTAssertEqual(rootInvalidations, 0, "Channel switch progress and failure dismissal must emit zero MumboSessionStore.objectWillChange events")
        XCTAssertEqual(switchEmissions, 5, "Leaf MumboChannelSwitchStore must emit once per distinct milestone (begin, connecting, midpoint, fail, dismiss)")
    }

    @MainActor
    func testNoOpSyncCallbacksEmitZeroRedundantSessionStoreInvalidations() async throws {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt-noop-sync",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-29T00:00:00Z"
        )
        try await transport.connect(using: join)

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)

        // Trigger repeated identical state/media/E2EE sync callbacks.
        for _ in 0..<5 {
            transport.onStateChange?()
            transport.onMediaStateChange?()
            transport.onE2EEStateChange?(transport.e2eeState)
        }

        XCTAssertEqual(rootInvalidations, 0, "No-op syncFromTransport/syncMediaFromTransport/syncE2EEFromTransport calls must emit zero MumboSessionStore.objectWillChange events")
    }
}
