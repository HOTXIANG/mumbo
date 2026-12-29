import Combine
import Foundation
import XCTest
@testable import MumboCore

private final class ChannelSwitchStubURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var asyncDelayByPathPrefix: [String: TimeInterval] = [:]

    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let path = request.url?.path ?? ""
        let delay = Self.asyncDelayByPathPrefix.first(where: { path.hasPrefix($0.key) })?.value ?? 0
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let deliver = { [weak self] in
            guard let self, !self.cancelled else { return }
            do {
                let (response, data) = try handler(request)
                guard !self.cancelled else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.cancelled else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }

        if delay > 0 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}

final class ChannelSwitchTransitionTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "com.mumbo.tests.channel-switch.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        ChannelSwitchStubURLProtocol.handler = nil
        ChannelSwitchStubURLProtocol.asyncDelayByPathPrefix = [:]
    }

    override func tearDown() {
        ChannelSwitchStubURLProtocol.handler = nil
        ChannelSwitchStubURLProtocol.asyncDelayByPathPrefix = [:]
        if let name = defaultsSuiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    private func makeStubClient(baseURL: URL = URL(string: "https://demo.mumbo.example")!) -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChannelSwitchStubURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func makeJSONResponse(for request: URLRequest, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private func makeChannel(
        id: String,
        name: String,
        roomName: String? = nil,
        isPasswordProtected: Bool = false,
        e2eeEnabled: Bool = false
    ) -> MumboChannel {
        MumboChannel(
            id: id,
            parentID: id == "root" ? nil : "root",
            name: name,
            description: "\(name) description",
            position: 0,
            hasPassword: isPasswordProtected,
            roomName: roomName ?? "mumbo-\(id)",
            e2eeEnabled: e2eeEnabled,
            e2eeMode: e2eeEnabled ? .sframeRatchet : E2EEMode.none,
            createdAt: "2026-12-25T00:00:00Z"
        )
    }

    @MainActor
    private func makeStore(
        transport: MockVoiceTransport,
        channels: [MumboChannel],
        livekitURL: String = "wss://livekit.mumbo.example",
        passwordRequiredChannelIDs: Set<String> = [],
        postJoinBackgroundRefreshDelay: Duration = .milliseconds(275),
        keepEventStreamOpen: Bool = false,
        presenceHook: (() -> Void)? = nil
    ) async -> (MumboSessionStore, MumboServerBookmark) {
        let serverInfo = MumboServerInfo(
            name: "Demo Server",
            version: "1.0.0",
            protocolVersion: "1",
            livekitURL: livekitURL,
            rootChannelID: "root",
            channelCount: channels.count,
            serverID: "srv-demo"
        )

        ChannelSwitchStubURLProtocol.handler = { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            if path == "/api/v1/server" {
                return (self.makeJSONResponse(for: request), try encoder.encode(serverInfo))
            }
            if path == "/api/v1/channels" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["channels": channels]))
            }
            if path == "/api/v1/presence" {
                presenceHook?()
                return (self.makeJSONResponse(for: request), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasPrefix("/api/v1/channels/") && path.hasSuffix("/token") {
                let parts = path.split(separator: "/")
                let channelID = parts.count >= 4 ? String(parts[3]) : "root"
                if passwordRequiredChannelIDs.contains(channelID) {
                    let body = Data(#"{"error":{"code":"channel_password_required","message":"Password required"}}"#.utf8)
                    return (self.makeJSONResponse(for: request, status: 403), body)
                }
                let matched = channels.first(where: { $0.id == channelID })
                let token = JoinTokenResponse(
                    url: livekitURL,
                    token: "synthetic-jwt-\(channelID)",
                    channelID: channelID,
                    roomName: matched?.roomName ?? "mumbo-\(channelID)",
                    identity: "alice",
                    displayName: "Alice",
                    e2eeEnabled: matched?.isE2EEEnabled ?? false,
                    e2eeMode: matched?.effectiveE2EEMode ?? E2EEMode.none,
                    expiresAt: "2026-12-31T23:59:59Z"
                )
                return (self.makeJSONResponse(for: request), try encoder.encode(token))
            }
            if path == "/healthz" {
                return (self.makeJSONResponse(for: request), Data(#"{"status":"ok"}"#.utf8))
            }
            return (self.makeJSONResponse(for: request, status: 404), Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    if keepEventStreamOpen {
                        continuation.onTermination = { _ in }
                    } else {
                        continuation.finish()
                    }
                }
            },
            apiClientFactory: { [self] url in self.makeStubClient(baseURL: url) },
            postJoinBackgroundRefreshDelay: postJoinBackgroundRefreshDelay
        )
        let bookmark = MumboServerBookmark(
            name: "Demo Server",
            baseURLString: "https://demo.mumbo.example",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        return (store, bookmark)
    }

    // MARK: - Pure Model Tests

    func testPhaseProgressionMonotonicGenerationAndStaleRejection() {
        var transition = ChannelSwitchTransition.idle
        XCTAssertTrue(transition.isIdle)
        XCTAssertEqual(transition.progress, 0.0)

        transition = transition.begin(
            generation: 1,
            sourceChannelID: "root",
            targetChannelID: "lobby",
            targetChannelName: "Lobby",
            nowUptimeNs: 100
        )
        XCTAssertTrue(transition.isSwitching)
        XCTAssertEqual(transition.generation, 1)
        XCTAssertEqual(transition.phase, .requestingToken)
        XCTAssertEqual(transition.progress, ChannelSwitchPhase.requestingToken.defaultProgress, accuracy: 1e-6)
        XCTAssertTrue(transition.isTargeting(channelID: "lobby"))
        XCTAssertFalse(transition.isTargeting(channelID: "root"))

        // Stale begin is ignored.
        let ignoredBegin = transition.begin(
            generation: 1,
            sourceChannelID: "root",
            targetChannelID: "stale",
            targetChannelName: "Stale",
            nowUptimeNs: 110
        )
        XCTAssertEqual(ignoredBegin, transition)

        // Stale advance is ignored.
        let ignoredAdvance = transition.advance(to: .connectingMedia, generation: 0)
        XCTAssertEqual(ignoredAdvance, transition)

        // Progress never regresses within a generation.
        transition = transition.advance(to: .connectingMedia, generation: 1)
        XCTAssertEqual(transition.progress, 0.55, accuracy: 1e-6)
        transition = transition.advance(to: .requestingToken, progress: 0.10, generation: 1)
        XCTAssertEqual(transition.progress, 0.55, accuracy: 1e-6)

        transition = transition.advance(to: .finalizing, progress: 1.8, generation: 1)
        XCTAssertEqual(transition.progress, 1.0, accuracy: 1e-6)

        // Stale complete / fail are ignored.
        XCTAssertEqual(transition.complete(generation: 0), transition)
        XCTAssertEqual(transition.fail(message: "old error", generation: 0), transition)

        // Matching complete settles to .idle while keeping generation high-water mark.
        let completed = transition.complete(generation: 1)
        XCTAssertTrue(completed.isIdle)
        XCTAssertEqual(completed.generation, 1)
        XCTAssertEqual(completed.progress, 1.0, accuracy: 1e-6)
        XCTAssertNil(completed.targetChannelID)

        // Full reset clears back to .idle (gen 0).
        XCTAssertEqual(completed.reset(), .idle)
        XCTAssertEqual(completed.reset(keepingGeneration: true).generation, 1)
    }

    func testFailureMessageRedactsJWTsAndSecrets() {
        let fakeJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSJ9.signaturePart12345678"
        let raw = "Join failed: https://voice.mumbo.example/rtc?sig=secret-sig-value#frag token=\(fakeJWT) password=hunter2 stream_key=live_secret_key\nsecond line"
        let transition = ChannelSwitchTransition.begin(
            generation: 2,
            sourceChannelID: "root",
            targetChannelID: "ops",
            targetChannelName: "Operations"
        ).fail(message: raw, generation: 2)

        XCTAssertTrue(transition.isFailed)
        let sanitized = transition.failureMessage ?? ""
        XCTAssertFalse(sanitized.contains(fakeJWT))
        XCTAssertFalse(sanitized.contains("hunter2"))
        XCTAssertFalse(sanitized.contains("live_secret_key"))
        XCTAssertFalse(sanitized.contains("secret-sig-value"))
        XCTAssertFalse(sanitized.contains("#frag"))
        XCTAssertFalse(sanitized.contains("\n"))
        XCTAssertTrue(sanitized.contains(MumboLogRedactor.redactedValue))
        XCTAssertTrue(transition.accessibilityAnnouncement?.contains("Operations") == true)
    }

    func testServerOriginNormalization() {
        XCTAssertTrue(
            ChannelSwitchTransition.isSameServerOrigin(
                "wss://voice.mumbo.example/rtc",
                "WSS://VOICE.MUMBO.EXAMPLE:443/other"
            )
        )
        XCTAssertTrue(
            ChannelSwitchTransition.isSameServerOrigin(
                "ws://localhost",
                "ws://localhost:80/rtc"
            )
        )
        XCTAssertFalse(
            ChannelSwitchTransition.isSameServerOrigin(
                "wss://voice-a.mumbo.example",
                "wss://voice-b.mumbo.example"
            )
        )
        XCTAssertFalse(
            ChannelSwitchTransition.isSameServerOrigin(
                "wss://voice.mumbo.example",
                "ws://voice.mumbo.example"
            )
        )
        // Must fail closed on userinfo, empty '@', backslashes, zero/invalid ports, and whitespace/control chars.
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://userA@voice.mumbo.example"))
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://userB:secret@voice.mumbo.example"))
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://@voice.mumbo.example"))
        XCTAssertFalse(
            ChannelSwitchTransition.isSameServerOrigin(
                "wss://userA@voice.mumbo.example",
                "wss://userB:secret@voice.mumbo.example"
            )
        )
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://voice.mumbo.example:0"))
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://voice.mumbo.example\\evil"))
        XCTAssertNil(ChannelSwitchTransition.normalizedServerOriginKey(for: "wss://voice.mumbo.example/\nrtc"))
        XCTAssertFalse(ChannelSwitchTransition.isSameServerOrigin("invalid", "wss://voice.mumbo.example"))
    }

    // MARK: - Store Warm-Switch & Concurrency Tests

    @MainActor
    func testWarmSameServerSwitchAvoidsDoubleDisconnectAndRedundantAudioRPCs() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let lounge = makeChannel(id: "lounge", name: "Lounge")
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(transport: transport, channels: [root, lounge])

        await store.joinChannel(root)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(transport.setDeafenedCallCount, 0)
        XCTAssertEqual(transport.setMutedCallCount, 0)

        let switchCountBefore = transport.switchChannelCallCount
        await store.joinChannel(lounge)
        XCTAssertEqual(store.activeChannelID, "lounge")
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        XCTAssertEqual(transport.disconnectCallCount, 0, "Warm same-server switch must not call disconnect() first")
        XCTAssertEqual(transport.switchChannelCallCount, switchCountBefore + 1)
        XCTAssertEqual(transport.lastPreserveAudioSession, true)
        XCTAssertEqual(transport.lastPreserveParticipantAudioSettings, true)
        XCTAssertEqual(transport.setDeafenedCallCount, 0, "Pre-applied deafen intent should skip redundant post-connect RPC")
        XCTAssertEqual(transport.setMutedCallCount, 0, "Pre-applied mute intent should skip redundant post-connect RPC")
        XCTAssertFalse(store.isLoading, "Channel switch must not hold coarse isLoading lock")
        await store.disconnectFromServer()
    }

    @MainActor
    func testNonBlockingPostConnectPresenceRefresh() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let lounge = makeChannel(id: "lounge", name: "Lounge")
        let presenceFinished = expectation(description: "background presence finishes later")
        presenceFinished.assertForOverFulfill = false
        let fulfillLock = NSLock()
        var allowPresenceSignal = false
        var didFulfill = false
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(
            transport: transport,
            channels: [root, lounge],
            presenceHook: {
                fulfillLock.lock()
                let shouldFulfill = allowPresenceSignal && !didFulfill
                if shouldFulfill { didFulfill = true }
                fulfillLock.unlock()
                if shouldFulfill {
                    presenceFinished.fulfill()
                }
            }
        )

        fulfillLock.withLock {
            allowPresenceSignal = true
        }
        ChannelSwitchStubURLProtocol.asyncDelayByPathPrefix = ["/api/v1/presence": 0.45]

        let clock = ContinuousClock()
        let start = clock.now
        await store.joinChannel(lounge)
        let elapsed = start.duration(to: clock.now)
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15

        XCTAssertEqual(store.activeChannelID, "lounge")
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        XCTAssertLessThan(elapsedMs, 350.0, "joinChannel must return before slow background presence refresh")

        await fulfillment(of: [presenceFinished], timeout: 2.0)
        await store.disconnectFromServer()
    }

    @MainActor
    func testRapidBThenCLatestWinsCancellation() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let chanB = makeChannel(id: "chan-b", name: "Room B")
        let chanC = makeChannel(id: "chan-c", name: "Room C")
        let transport = MockVoiceTransport()
        transport.perRoomConnectDelayNs = [
            "mumbo-chan-b": 600_000_000,
            "mumbo-chan-c": 20_000_000
        ]
        let (store, _) = await makeStore(transport: transport, channels: [root, chanB, chanC])
        _ = await store.joinChannel(root)

        let taskB = Task { await store.joinChannel(chanB) }
        try? await Task.sleep(nanoseconds: 40_000_000)
        // Optimistic target must reflect B before C supersedes it.
        XCTAssertTrue(store.channelSwitchTransition.isTargeting(channelID: "chan-b"))
        XCTAssertEqual(store.activeChannelID, "root", "Warm switch must preserve activeChannelID until destination connects")

        let taskC = Task { await store.joinChannel(chanC) }
        await taskC.value
        await taskB.value

        XCTAssertEqual(store.activeChannelID, "chan-c")
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        XCTAssertEqual(transport.lastJoinToken?.channelID, "chan-c")
        XCTAssertEqual(store.toast?.message, "Joined Room C")
        await store.disconnectFromServer()
    }

    @MainActor
    func testPasswordChallengeAndSwitchErrorPreserveConnectedChannel() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let locked = makeChannel(id: "locked", name: "Secret Room", isPasswordProtected: true)
        let broken = makeChannel(id: "broken", name: "Broken Room")
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(
            transport: transport,
            channels: [root, locked, broken],
            passwordRequiredChannelIDs: ["locked"]
        )

        _ = await store.joinChannel(root)
        XCTAssertEqual(store.activeChannelID, "root")

        // Password-protected switch keeps root connected and raises prompt.
        await store.joinChannel(locked, isUserInitiated: true)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(store.pendingPasswordPrompt?.channel.id, "locked")
        XCTAssertTrue(store.channelSwitchTransition.isIdle)

        store.cancelPendingChannelPassword()

        // Transport switch failure keeps root connected and sets redacted .failed transition.
        transport.nextSwitchError = MumboAPIError.httpError(
            statusCode: 500,
            code: "media_unavailable",
            message: "SFU unreachable token=super-secret-jwt"
        )
        await store.joinChannel(broken)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertTrue(store.channelSwitchTransition.isFailed)
        XCTAssertFalse(store.channelSwitchTransition.failureMessage?.contains("super-secret-jwt") ?? false)

        store.dismissChannelSwitchFailure()
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        await store.disconnectFromServer()
    }

    @MainActor
    func testLeaveAndDisconnectCancelSwitchAndPerformFullTeardown() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let lounge = makeChannel(id: "lounge", name: "Lounge")
        let transport = MockVoiceTransport()
        transport.perRoomConnectDelayNs = ["mumbo-lounge": 500_000_000]
        let (store, _) = await makeStore(transport: transport, channels: [root, lounge])

        _ = await store.joinChannel(root)
        let inFlight = Task { await store.joinChannel(lounge) }
        try? await Task.sleep(nanoseconds: 30_000_000)

        await store.leaveChannel()
        await inFlight.value

        XCTAssertNil(store.activeChannelID)
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        XCTAssertGreaterThanOrEqual(transport.disconnectCallCount, 1)

        await store.disconnectFromServer()
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        XCTAssertGreaterThanOrEqual(transport.disconnectCallCount, 2)
    }

    @MainActor
    func testE2EEWarmSwitchZeroizesPriorRoomKeyWithoutStagedKey() async throws {
        let chanA = makeChannel(id: "sec-a", name: "Secure A", e2eeEnabled: true)
        let chanB = makeChannel(id: "sec-b", name: "Secure B", e2eeEnabled: true)
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(transport: transport, channels: [chanA, chanB])

        let keyA = try MumboE2EEKeyMaterial(
            keyData: Data(repeating: 0x42, count: 32),
            keyIndex: 1,
            epoch: 1,
            mode: .sframeRatchet
        )
        try await transport.configureE2EE(MumboE2EEConfiguration.forMode(.sframeRatchet), initialKey: keyA)

        await store.joinChannel(chanA)
        XCTAssertEqual(store.activeChannelID, "sec-a")
        XCTAssertTrue(transport.hasRetainedE2EEKeyMaterial)

        await store.joinChannel(chanB)
        XCTAssertEqual(store.activeChannelID, "sec-b")
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial, "Warm switch without a staged key must zeroize prior room E2EE key material")
        XCTAssertEqual(transport.e2eeState, .keyMismatch)
        await store.disconnectFromServer()
    }

    @MainActor
    func testSpeculativeTokenFetchPrewarmsAndReusesSingleTokenCallWithServerTiming() async throws {
        let root = makeChannel(id: "root", name: "Lobby")
        let lounge = makeChannel(id: "lounge", name: "Lounge")
        let serverInfo = MumboServerInfo(
            name: "Fast Server",
            version: "1.0.0",
            protocolVersion: "1",
            livekitURL: "wss://sfu.mumbo.example",
            rootChannelID: "root",
            channelCount: 2,
            serverID: "srv-fast"
        )

        let lock = NSLock()
        var tokenRequestPaths: [String] = []
        var serverInfoResolved = false
        var tokenStartedBeforeServerFinished = false

        // Dispatch /api/v1/server asynchronously so we never block URLSession's loader queue.
        ChannelSwitchStubURLProtocol.asyncDelayByPathPrefix = ["/api/v1/server": 0.15]
        ChannelSwitchStubURLProtocol.handler = { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            if path == "/api/v1/server" {
                lock.lock()
                serverInfoResolved = true
                lock.unlock()
                return (self.makeJSONResponse(for: request), try encoder.encode(serverInfo))
            }
            if path == "/api/v1/channels" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["channels": [root, lounge]]))
            }
            if path == "/api/v1/presence" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["participants": [PresenceParticipant]()]))
            }
            if path.hasSuffix("/token") {
                lock.lock()
                tokenRequestPaths.append(path)
                if !serverInfoResolved {
                    tokenStartedBeforeServerFinished = true
                }
                lock.unlock()
                let join = JoinTokenResponse(
                    url: "wss://sfu.mumbo.example",
                    token: "jwt-speculative-secret",
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: "2026-12-31T00:00:00Z"
                )
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "Server-Timing": "acl;dur=5.2, conflict;dur=0.0, mint;dur=1.8"
                    ]
                )!
                return (resp, try encoder.encode(join))
            }
            return (self.makeJSONResponse(for: request, status: 404), Data())
        }

        let transport = MockVoiceTransport()
        let suiteName = "mumbo.speculative.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { [self] url in self.makeStubClient(baseURL: url) }
        )
        let bookmark = MumboServerBookmark(
            name: "Fast Server",
            baseURLString: "https://mumbo.example",
            identity: "alice",
            displayName: "Alice"
        )

        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(transport.prewarmedURLs, ["wss://sfu.mumbo.example"])
        XCTAssertEqual(tokenRequestPaths, ["/api/v1/channels/root/token"])
        XCTAssertTrue(tokenStartedBeforeServerFinished, "speculative token fetch must overlap fetchServerInfo()")
        XCTAssertEqual(transport.lastTokenServerTiming?.aclMs, 5.2)
        XCTAssertEqual(transport.lastTokenServerTiming?.conflictMs, 0.0)
        XCTAssertEqual(transport.lastTokenServerTiming?.mintMs, 1.8)
        XCTAssertNotNil(transport.lastServerConnectMs)
        XCTAssertNotNil(transport.lastTokenMintMs)
        await store.disconnectFromServer()
    }

    @MainActor
    func testSpeculativeTokenFallsBackToRootOnDeletedOrPasswordGatedSavedChannelWithoutJWTLeak() async throws {
        let root = makeChannel(id: "root", name: "Lobby")
        let serverInfo = MumboServerInfo(
            name: "Fallback Server",
            version: "1.0.0",
            protocolVersion: "1",
            livekitURL: nil,
            rootChannelID: "root",
            channelCount: 1,
            serverID: "srv-fallback"
        )

        let lock = NSLock()
        var requestedPaths: [String] = []
        let secretJWT = "eyJhbGciOiJIUzI1NiJ9.supersecret.signature"

        ChannelSwitchStubURLProtocol.handler = { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            if path == "/api/v1/server" {
                return (self.makeJSONResponse(for: request), try encoder.encode(serverInfo))
            }
            if path == "/api/v1/channels" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["channels": [root]]))
            }
            if path == "/api/v1/presence" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["participants": [PresenceParticipant]()]))
            }
            if path == "/api/v1/channels/deleted-chan/token" {
                lock.lock(); requestedPaths.append(path); lock.unlock()
                let err = Data("{\"error\":{\"code\":\"not_found\",\"message\":\"gone token=\(secretJWT)\"}}".utf8)
                return (self.makeJSONResponse(for: request, status: 404), err)
            }
            if path == "/api/v1/channels/root/token" {
                lock.lock(); requestedPaths.append(path); lock.unlock()
                let join = JoinTokenResponse(
                    url: "wss://sfu.fallback.example",
                    token: secretJWT,
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: "2026-12-31T00:00:00Z"
                )
                return (self.makeJSONResponse(for: request), try encoder.encode(join))
            }
            return (self.makeJSONResponse(for: request, status: 404), Data())
        }

        let transport = MockVoiceTransport()
        let suiteName = "mumbo.speculative.fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let restoreStore = MumboSessionRestoreStore(userDefaults: defaults)
        restoreStore.save(
            MumboSessionRestoreTarget(
                canonicalServerURL: "https://mumbo.example",
                serverKey: "srv-fallback",
                identity: "alice",
                channelID: "deleted-chan",
                displayName: "Alice",
                wasMuted: false,
                wasDeafened: false
            ),
            serverKey: "srv-fallback",
            identity: "alice"
        )

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { [self] url in self.makeStubClient(baseURL: url) }
        )
        let bookmark = MumboServerBookmark(
            name: "Fallback Server",
            baseURLString: "https://mumbo.example",
            identity: "alice",
            displayName: "Alice"
        )

        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertTrue(transport.prewarmedURLs.isEmpty)
        XCTAssertTrue(requestedPaths.contains("/api/v1/channels/deleted-chan/token"))
        XCTAssertTrue(requestedPaths.contains("/api/v1/channels/root/token"))
        XCTAssertFalse(store.toast?.message.contains(secretJWT) ?? false)
        await store.disconnectFromServer()
    }

    @MainActor
    func testSpeculativeTokenSkippedWhenAutoJoinRootFalse() async throws {
        let root = makeChannel(id: "root", name: "Lobby")
        let serverInfo = MumboServerInfo(
            name: "Browse Server",
            version: "1.0.0",
            protocolVersion: "1",
            livekitURL: "wss://sfu.browse.example",
            rootChannelID: "root",
            channelCount: 1,
            serverID: "srv-browse"
        )

        let lock = NSLock()
        var tokenCallCount = 0

        ChannelSwitchStubURLProtocol.handler = { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            if path == "/api/v1/server" {
                return (self.makeJSONResponse(for: request), try encoder.encode(serverInfo))
            }
            if path == "/api/v1/channels" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["channels": [root]]))
            }
            if path == "/api/v1/presence" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["participants": [PresenceParticipant]()]))
            }
            if path.hasSuffix("/token") {
                lock.lock(); tokenCallCount += 1; lock.unlock()
                return (self.makeJSONResponse(for: request, status: 500), Data())
            }
            return (self.makeJSONResponse(for: request, status: 404), Data())
        }

        let transport = MockVoiceTransport()
        let suiteName = "mumbo.speculative.browse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { [self] url in self.makeStubClient(baseURL: url) }
        )
        let bookmark = MumboServerBookmark(
            name: "Browse Server",
            baseURLString: "https://mumbo.example",
            identity: "alice",
            displayName: "Alice"
        )

        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertNil(store.activeChannelID)
        XCTAssertEqual(tokenCallCount, 0)
        XCTAssertEqual(transport.prewarmedURLs, ["wss://sfu.browse.example"])
        await store.disconnectFromServer()
    }

    @MainActor
    func testSpeculativeTokenFallsBackOnPasswordGatedChannelWithoutJWTLeak() async throws {
        let root = makeChannel(id: "root", name: "Lobby")
        let locked = makeChannel(id: "locked", name: "Locked", isPasswordProtected: true)
        let serverInfo = MumboServerInfo(
            name: "Locked Server",
            version: "1.0.0",
            protocolVersion: "1",
            livekitURL: "wss://sfu.locked.example",
            rootChannelID: "root",
            channelCount: 2,
            serverID: "srv-locked"
        )

        let lock = NSLock()
        var requestedPaths: [String] = []
        let secretJWT = "eyJhbGciOiJIUzI1NiJ9.lockedsecret.signature"

        ChannelSwitchStubURLProtocol.handler = { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            if path == "/api/v1/server" {
                return (self.makeJSONResponse(for: request), try encoder.encode(serverInfo))
            }
            if path == "/api/v1/channels" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["channels": [root, locked]]))
            }
            if path == "/api/v1/presence" {
                return (self.makeJSONResponse(for: request), try encoder.encode(["participants": [PresenceParticipant]()]))
            }
            if path == "/api/v1/channels/locked/token" {
                lock.lock(); requestedPaths.append(path); lock.unlock()
                let err = Data("{\"error\":{\"code\":\"channel_password_required\",\"message\":\"pw needed token=\(secretJWT)\"}}".utf8)
                return (self.makeJSONResponse(for: request, status: 403), err)
            }
            if path == "/api/v1/channels/root/token" {
                lock.lock(); requestedPaths.append(path); lock.unlock()
                let join = JoinTokenResponse(
                    url: "wss://sfu.locked.example",
                    token: secretJWT,
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: "2026-12-31T00:00:00Z"
                )
                return (self.makeJSONResponse(for: request), try encoder.encode(join))
            }
            return (self.makeJSONResponse(for: request, status: 404), Data())
        }

        let transport = MockVoiceTransport()
        let suiteName = "mumbo.speculative.locked.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let restoreStore = MumboSessionRestoreStore(userDefaults: defaults)
        restoreStore.save(
            MumboSessionRestoreTarget(
                canonicalServerURL: "https://mumbo.example",
                serverKey: "srv-locked",
                identity: "alice",
                channelID: "locked",
                displayName: "Alice",
                wasMuted: false,
                wasDeafened: false
            ),
            serverKey: "srv-locked",
            identity: "alice"
        )

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { [self] url in self.makeStubClient(baseURL: url) }
        )
        let bookmark = MumboServerBookmark(
            name: "Locked Server",
            baseURLString: "https://mumbo.example",
            identity: "alice",
            displayName: "Alice"
        )

        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertTrue(requestedPaths.contains("/api/v1/channels/locked/token"))
        XCTAssertTrue(requestedPaths.contains("/api/v1/channels/root/token"))
        XCTAssertFalse(store.toast?.message.contains(secretJWT) ?? false)
        await store.disconnectFromServer()
    }

    @MainActor
    func testCoarseSwitchMilestonesIsolateSessionStoreDuringSlowConnect() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let lounge = makeChannel(id: "lounge", name: "Lounge")
        let transport = MockVoiceTransport()
        transport.perRoomConnectDelayNs = ["mumbo-lounge": 500_000_000]
        let (store, _) = await makeStore(
            transport: transport,
            channels: [root, lounge],
            keepEventStreamOpen: true
        )
        _ = await store.joinChannel(root)

        var cancellables = Set<AnyCancellable>()
        var observedTransitions: [ChannelSwitchTransition] = []
        var rootEmissionsDuringProgressSleep = 0
        var isMeasuringProgressWindow = false
        var midpointObservedWhileInFlight = false

        store.channelSwitchStore.$transition
            .dropFirst()
            .sink { transition in
                observedTransitions.append(transition)
                if isMeasuringProgressWindow && transition.phase == .connectingMedia && transition.progress == 0.78 {
                    midpointObservedWhileInFlight = true
                }
            }
            .store(in: &cancellables)
        store.objectWillChange
            .sink {
                if isMeasuringProgressWindow {
                    rootEmissionsDuringProgressSleep += 1
                }
            }
            .store(in: &cancellables)

        transport.onConnectStarted = { roomName in
            guard roomName == "mumbo-lounge" else { return }
            isMeasuringProgressWindow = true
        }
        let joinTask = Task { await store.joinChannel(lounge) }
        try? await Task.sleep(for: .milliseconds(380))
        let rootEmissionsAtMidpoint = rootEmissionsDuringProgressSleep
        let sawMidpoint = midpointObservedWhileInFlight
        isMeasuringProgressWindow = false
        await joinTask.value

        XCTAssertTrue(sawMidpoint, "Expected single coarse 0.78 midpoint milestone during 500 ms media connect")
        XCTAssertEqual(rootEmissionsAtMidpoint, 0, "connectingMedia progress milestone (0.55 -> 0.78) must emit zero MumboSessionStore.objectWillChange events")
        let connectingProgresses = observedTransitions
            .filter { $0.phase == .connectingMedia }
            .map(\.progress)
        XCTAssertEqual(connectingProgresses, [0.55, 0.78], "Slow media handoff must emit only coarse milestones (0.55 and 0.78), not a 10-tick storm")
        XCTAssertTrue(store.channelSwitchTransition.isIdle)
        await store.disconnectFromServer()
    }

    @MainActor
    func testDeferredPostJoinRefreshCancelsOnDisconnectAndSupersededSwitch() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let chanB = makeChannel(id: "chan-b", name: "Room B")
        let chanC = makeChannel(id: "chan-c", name: "Room C")
        let lock = NSLock()
        var presenceCount = 0
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(
            transport: transport,
            channels: [root, chanB, chanC],
            postJoinBackgroundRefreshDelay: .milliseconds(250),
            keepEventStreamOpen: true,
            presenceHook: {
                lock.lock()
                presenceCount += 1
                lock.unlock()
            }
        )

        // Initial connect issued 1 presence request; reset baseline after connect settles.
        let baselineAfterConnect = lock.withLock { presenceCount }

        // 1. Join B and disconnect before the 250 ms delay expires -> 0 background refreshes.
        _ = await store.joinChannel(chanB)
        await store.disconnectFromServer()
        try? await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(
            lock.withLock { presenceCount },
            baselineAfterConnect,
            "disconnectFromServer() before postJoinBackgroundRefreshDelay must cancel deferred refresh before issuing HTTP requests"
        )

        // 2. Reconnect, join B, then immediately supersede with C before delay expires -> only C's refresh fires.
        let (store2, _) = await makeStore(
            transport: MockVoiceTransport(),
            channels: [root, chanB, chanC],
            postJoinBackgroundRefreshDelay: .milliseconds(250),
            keepEventStreamOpen: true,
            presenceHook: {
                lock.lock()
                presenceCount += 1
                lock.unlock()
            }
        )
        let baseline2 = lock.withLock { presenceCount }
        _ = await store2.joinChannel(chanB)
        try? await Task.sleep(for: .milliseconds(40))
        _ = await store2.joinChannel(chanC)
        XCTAssertEqual(
            lock.withLock { presenceCount },
            baseline2,
            "Deferred background refresh must not fire immediately during channel switch handoff"
        )
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(
            lock.withLock { presenceCount },
            baseline2 + 1,
            "Superseded switch B->C must cancel B's deferred refresh so only C refreshes once"
        )
        await store2.disconnectFromServer()
    }

    @MainActor
    func testNoOpRefreshChannelsAndPresenceSkipsRedundantInvalidations() async {
        let root = makeChannel(id: "root", name: "Lobby")
        let transport = MockVoiceTransport()
        let (store, _) = await makeStore(transport: transport, channels: [root])

        // First silent refresh primes hasLoadedInitialPresence and populates identical data.
        await store.refreshChannelsAndPresence()

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)

        await store.refreshChannelsAndPresence()
        XCTAssertEqual(rootInvalidations, 0, "Identical channels and presence payload must not emit MumboSessionStore.objectWillChange")
        await store.disconnectFromServer()
    }
}
