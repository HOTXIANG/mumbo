import Foundation
import XCTest
@testable import MumboCore

private final class Issue324StubURLProtocol: URLProtocol, @unchecked Sendable {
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

final class SessionRestoreAndClientErrorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "mumbo.issue324.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        Issue324StubURLProtocol.handler = nil
    }

    override func tearDown() {
        Issue324StubURLProtocol.handler = nil
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStubClient(baseURL: URL = URL(string: "https://mumbo.example.test")!) -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Issue324StubURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func makeResponse(_ request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    // MARK: - VoiceConnectionOptions & Preferences

    func testVoiceConnectionOptionsDefaultsAndIcePolicy() {
        let defaults = VoiceConnectionOptions.default
        XCTAssertTrue(defaults.singlePeerConnection)
        XCTAssertTrue(defaults.autoReconnect)
        XCTAssertFalse(defaults.forceRelay)
        XCTAssertEqual(defaults.iceTransportPolicy, .all)

        let relay = VoiceConnectionOptions(singlePeerConnection: true, autoReconnect: false, forceRelay: true)
        XCTAssertFalse(relay.autoReconnect)
        XCTAssertTrue(relay.forceRelay)
        XCTAssertEqual(relay.iceTransportPolicy, .relay)
    }

    @MainActor
    func testPreferencesPersistAutoReconnectAndForceRelayAndBindToTransport() {
        let prefs1 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(prefs1.autoReconnectEnabled)
        XCTAssertFalse(prefs1.forceRelayEnabled)
        XCTAssertEqual(prefs1.voiceConnectionOptions.iceTransportPolicy, .all)

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs1
        )
        XCTAssertTrue(transport.connectionOptions.autoReconnect)
        XCTAssertFalse(transport.connectionOptions.forceRelay)

        prefs1.autoReconnectEnabled = false
        prefs1.forceRelayEnabled = true
        XCTAssertFalse(transport.connectionOptions.autoReconnect)
        XCTAssertTrue(transport.connectionOptions.forceRelay)
        XCTAssertEqual(transport.connectionOptions.iceTransportPolicy, .relay)

        // Relaunch persistence check.
        let prefs2 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs2.autoReconnectEnabled)
        XCTAssertTrue(prefs2.forceRelayEnabled)
        XCTAssertEqual(prefs2.voiceConnectionOptions, VoiceConnectionOptions(singlePeerConnection: true, autoReconnect: false, forceRelay: true))
        _ = store
    }

    // MARK: - Session Restore Store

    func testSessionRestoreStoreScopesByServerKeyAndIdentityAndEnforcesDeafenImpliesMute() {
        let restoreStore = MumboSessionRestoreStore(userDefaults: defaults, storageKey: "restore.test.v1")
        let targetA = MumboSessionRestoreTarget(
            canonicalServerURL: "https://server-a.test",
            channelID: "lobby",
            displayName: "Alice",
            wasMuted: false,
            wasDeafened: true
        )
        restoreStore.save(targetA, serverKey: "srv-a", identity: "alice")

        let targetB = MumboSessionRestoreTarget(
            canonicalServerURL: "https://server-a.test",
            channelID: "music",
            displayName: "Bob",
            wasMuted: true,
            wasDeafened: false
        )
        restoreStore.save(targetB, serverKey: "srv-a", identity: "bob")

        let reloaded = MumboSessionRestoreStore(userDefaults: defaults, storageKey: "restore.test.v1")
        let loadedA = reloaded.load(serverKey: "srv-a", identity: "alice")
        XCTAssertEqual(loadedA?.channelID, "lobby")
        XCTAssertTrue(loadedA?.wasDeafened == true)
        XCTAssertTrue(loadedA?.wasMuted == true, "deafen => mute invariant must hold")

        let loadedB = reloaded.load(serverKey: "srv-a", identity: "bob")
        XCTAssertEqual(loadedB?.channelID, "music")
        XCTAssertFalse(loadedB?.wasDeafened == true)
        XCTAssertTrue(loadedB?.wasMuted == true)

        XCTAssertNil(reloaded.load(serverKey: "srv-b", identity: "alice"))
    }

    func testSessionRestoreStoreHandlesCorruptDataSafely() {
        defaults.set(Data("{invalid-json".utf8), forKey: "restore.corrupt.v1")
        let restoreStore = MumboSessionRestoreStore(userDefaults: defaults, storageKey: "restore.corrupt.v1")
        XCTAssertNil(restoreStore.load(serverKey: "srv-a", identity: "alice"))
    }

    // MARK: - MumboSessionStore Restoration & Fallback

    @MainActor
    func testSessionStoreRestoresLastChannelAndIntentAndFallsBackToRootWhenDeletedOrForbidden() async throws {
        var channelsJSON = """
        {"channels":[
          {"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"},
          {"id":"squad","parent_id":"root","name":"Squad","description":"","position":1,"max_users":0,"room_name":"mumbo-squad","created_at":"2026-01-01T00:00:00Z"}
        ]}
        """
        var forbidSquad = false

        Issue324StubURLProtocol.handler = { [self] request in
            let path = request.url!.path
            if path.hasSuffix("/api/v1/server") {
                let json = """
                {"server_id":"srv-1","name":"Test Server","version":"1.0.0","protocol_version":"1","livekit_url":"wss://livekit.example.test","root_channel_id":"root","channel_count":2}
                """
                return (makeResponse(request, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                return (makeResponse(request, status: 200), Data(channelsJSON.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (makeResponse(request, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasSuffix("/api/v1/events") {
                return (makeResponse(request, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            if path.contains("/channels/squad/token") && forbidSquad {
                return (makeResponse(request, status: 403), Data(#"{"error":{"code":"forbidden","message":"denied"}}"#.utf8))
            }
            if path.contains("/token") {
                let channelID = path.contains("/squad/") ? "squad" : "root"
                let json = """
                {
                  "url":"wss://livekit.example.test",
                  "token":"tok-\(channelID)",
                  "channel_id":"\(channelID)",
                  "room_name":"mumbo-\(channelID)",
                  "identity":"alice",
                  "display_name":"Alice",
                  "expires_at":"2099-01-01T00:00:00Z"
                }
                """
                return (makeResponse(request, status: 200), Data(json.utf8))
            }
            return (makeResponse(request, status: 404), Data(#"{}"#.utf8))
        }

        let bookmark = MumboServerBookmark(
            id: UUID(),
            name: "Test",
            baseURLString: "https://mumbo.example.test",
            identity: "alice",
            displayName: "Alice"
        )
        let clientFactory: @Sendable (URL) -> MumboAPIClient = { url in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Issue324StubURLProtocol.self]
            return MumboAPIClient(baseURL: url, session: URLSession(configuration: config))
        }

        // First session: join Squad and mute.
        let store1 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            apiClientFactory: clientFactory
        )
        await store1.connect(to: bookmark, autoJoinRoot: false)
        let squad = try XCTUnwrap(store1.channels.first(where: { $0.id == "squad" }))
        await store1.joinChannel(squad)
        await store1.toggleMute()
        XCTAssertTrue(store1.isMuted)
        let serverKey = try XCTUnwrap(store1.currentServerKey)
        XCTAssertEqual(store1.savedRestoreTarget(forServerKey: serverKey, identity: "alice")?.channelID, "squad")
        XCTAssertEqual(store1.savedRestoreTarget(forServerKey: serverKey, identity: "alice")?.wasMuted, true)

        // Second session (relaunch): restores Squad and muted state.
        let transport2 = MockVoiceTransport()
        let store2 = MumboSessionStore(
            voiceTransport: transport2,
            userDefaults: defaults,
            apiClientFactory: clientFactory
        )
        await store2.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store2.activeChannelID, "squad")
        XCTAssertTrue(store2.isMuted)
        XCTAssertTrue(transport2.isMuted)

        // Transient unmute during SDK reconnect must NOT clobber saved mute intent!
        XCTAssertTrue(transport2.simulateSDKReconnecting())
        try await transport2.setMuted(false)
        XCTAssertTrue(store2.isMuted, "transient callback during reconnect must not clobber saved mute intent")
        XCTAssertTrue(store2.savedIntentMuted)

        // Third session: Squad is forbidden (403) -> falls back to root with toast.
        forbidSquad = true
        let store3 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            apiClientFactory: clientFactory
        )
        await store3.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store3.activeChannelID, "root")
        XCTAssertTrue(store3.toast?.message.contains("unavailable") == true)

        // Fourth session: Squad was deleted -> falls back to root with toast.
        forbidSquad = false
        channelsJSON = """
        {"channels":[
          {"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}
        ]}
        """
        let restoreSeed = MumboSessionRestoreStore(userDefaults: defaults)
        restoreSeed.save(
            MumboSessionRestoreTarget(
                canonicalServerURL: "https://mumbo.example.test",
                channelID: "deleted-chan",
                displayName: "Alice",
                wasMuted: false,
                wasDeafened: true
            ),
            serverKey: serverKey,
            identity: "alice"
        )
        let store4 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            apiClientFactory: clientFactory
        )
        await store4.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store4.activeChannelID, "root")
        XCTAssertTrue(store4.isDeafened)
        XCTAssertTrue(store4.isMuted)
        XCTAssertTrue(store4.toast?.message.contains("deleted") == true)
    }

    // MARK: - Auto Reconnect Toggle & Path Signal Gate

    @MainActor
    func testAutoReconnectDisabledStopsOnRetryableDisconnect() async throws {
        let transport = MockVoiceTransport()
        transport.connectionOptions = VoiceConnectionOptions(singlePeerConnection: true, autoReconnect: false, forceRelay: false)
        let controller = MumboSessionController(
            transport: transport,
            sleepProvider: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        let join = JoinTokenResponse(
            url: "wss://livekit.example.test",
            token: "test-jwt-123",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2099-01-01T00:00:00Z"
        )
        try await controller.connect(using: join)
        controller.handleTransportDisconnected(reason: .networkLoss)
        XCTAssertEqual(controller.mediaPlaneState, .disconnected)
        XCTAssertEqual(controller.lastClientError, .networkUnavailable(message: "Network connection lost."))
    }

    @MainActor
    func testNetworkPathChangedNeverTearsDownActiveCall() async throws {
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(voiceTransport: transport, userDefaults: defaults)
        let join = JoinTokenResponse(
            url: "wss://livekit.example.test",
            token: "tok",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2099-01-01T00:00:00Z"
        )
        try await transport.connect(using: join)
        let disconnectsBefore = transport.disconnectCallCount

        store.handleNetworkPathChanged(isAvailable: false)
        XCTAssertFalse(store.isNetworkAvailable)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)

        store.handleNetworkPathChanged(isAvailable: true)
        XCTAssertTrue(store.isNetworkAvailable)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBefore)
    }

    // MARK: - Unified MumboClientError

    func testUnifiedClientErrorMappingAndSecretRedaction() {
        let secretJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjMifQ.signaturepart"

        let banned = MumboClientError.from(MumboAPIError.httpError(
            statusCode: 403,
            code: "user_banned",
            message: "You are banned token=\(secretJWT)"
        ))
        XCTAssertEqual(banned.category, .auth)
        XCTAssertEqual(banned.code, "banned")
        XCTAssertFalse(banned.isRetryable)
        XCTAssertFalse(banned.errorDescription?.contains(secretJWT) == true)

        let dup = MumboClientError.from(MumboAPIError.httpError(statusCode: 409, code: "identity_in_use", message: "in use"))
        XCTAssertEqual(dup.code, "duplicate_identity")
        XCTAssertEqual(dup.disconnectReason, .duplicateIdentityRejected)

        let unauth = MumboClientError.from(MumboAPIError.httpError(statusCode: 401, code: "token_expired", message: "Bearer \(secretJWT)"))
        XCTAssertEqual(unauth.category, .auth)
        XCTAssertFalse(unauth.errorDescription?.contains(secretJWT) == true)

        let unavailable = MumboClientError.from(MumboAPIError.httpError(statusCode: 503, code: "down", message: "maintenance"))
        XCTAssertEqual(unavailable.category, .controlPlane)
        XCTAssertTrue(unavailable.isRetryable)

        let locked = MumboClientError.from(MumboCredentialStoreError.interactionNotAllowed)
        XCTAssertEqual(locked, .credentialStoreLocked)
        XCTAssertEqual(locked.disconnectReason, .credentialStoreLocked)

        let micDenied = MumboClientError.from(MicrophonePermissionError.denied)
        XCTAssertEqual(micDenied, .microphonePermissionDenied)
        XCTAssertEqual(micDenied.category, .audio)

        let micRestricted = MumboClientError.from(MicrophonePermissionError.restricted)
        XCTAssertEqual(micRestricted, .microphonePermissionRestricted)

        let urlTimeout = MumboClientError.from(URLError(.timedOut))
        XCTAssertEqual(urlTimeout.code, "timeout")
        XCTAssertTrue(urlTimeout.isRetryable)

        let e2ee = MumboClientError.from(MumboE2EEError.notEnabled)
        XCTAssertEqual(e2ee.category, .media)

        let redacted = MumboClientError.redactSecrets("password=hunter2 stream_key=sk_live_abc123 Authorization: Bearer \(secretJWT)")
        XCTAssertFalse(redacted.contains("hunter2"))
        XCTAssertFalse(redacted.contains("sk_live_abc123"))
        XCTAssertFalse(redacted.contains(secretJWT))
        XCTAssertTrue(redacted.contains("<redacted>"))

        // Verify exact disconnect reason -> client error mapping.
        XCTAssertEqual(MumboClientError.fromDisconnectReason(.channelFull).code, "channel_full")
        XCTAssertEqual(MumboClientError.fromDisconnectReason(.kicked).code, "kicked")
        XCTAssertEqual(MumboClientError.fromDisconnectReason(.invalidConfiguration).category, .media)
    }

    // MARK: - Background Task Controller (Sync Expiry, Stale Callback Isolation, Deinit Cleanup)

    private final class MockBackgroundTaskDriver: MumboBackgroundTaskDriver, @unchecked Sendable {
        private let lock = NSLock()
        var nextID: UInt64 = 1
        var endedIDs: [UInt64] = []
        var handlers: [UInt64: @Sendable () -> Void] = [:]
        var expireSynchronouslyOnNextBegin = false

        func beginTask(named name: String, onExpiration: @escaping @Sendable () -> Void) -> UInt64? {
            lock.lock()
            let id = nextID
            nextID += 1
            let syncExpire = expireSynchronouslyOnNextBegin
            expireSynchronouslyOnNextBegin = false
            handlers[id] = onExpiration
            lock.unlock()

            if syncExpire {
                onExpiration()
            }
            return id
        }

        func endTask(id: UInt64) {
            lock.lock()
            endedIDs.append(id)
            lock.unlock()
        }

        func triggerExpiration(id: UInt64) {
            lock.lock()
            let handler = handlers[id]
            lock.unlock()
            handler?()
        }
    }

    func testBackgroundTaskControllerHandlesSyncExpiryStaleCallbacksDoubleEndAndDeinit() {
        let driver = MockBackgroundTaskDriver()

        // 1. Synchronous expiration during beginTask must never retain the dead ID.
        driver.expireSynchronouslyOnNextBegin = true
        let ctrl = MumboReconnectBackgroundTaskController(driver: driver)
        ctrl.begin()
        XCTAssertFalse(ctrl.isActive)
        XCTAssertNil(ctrl.activeTaskID)
        XCTAssertEqual(driver.endedIDs, [1])

        // 2. Stale expiration for task #2 after task #3 starts must NOT end task #3.
        ctrl.begin()
        XCTAssertEqual(ctrl.activeTaskID, 2)
        ctrl.begin() // idempotent
        XCTAssertEqual(ctrl.activeTaskID, 2)
        ctrl.end()
        ctrl.end() // idempotent double-end
        XCTAssertEqual(driver.endedIDs, [1, 2])

        ctrl.begin()
        XCTAssertEqual(ctrl.activeTaskID, 3)
        driver.triggerExpiration(id: 2) // stale callback
        XCTAssertTrue(ctrl.isActive)
        XCTAssertEqual(ctrl.activeTaskID, 3)
        XCTAssertEqual(driver.endedIDs, [1, 2])

        // 3. Deinit ends any active task cleanly.
        var scoped: MumboReconnectBackgroundTaskController? = MumboReconnectBackgroundTaskController(driver: driver)
        scoped?.begin()
        XCTAssertEqual(scoped?.activeTaskID, 4)
        scoped = nil
        XCTAssertEqual(driver.endedIDs, [1, 2, 4])

        // Clean up task #3.
        ctrl.end()
        XCTAssertEqual(driver.endedIDs, [1, 2, 4, 3])
    }

    func testBackgroundTaskControllerEndDuringBeginTaskEndsReturnedIDImmediately() {
        final class InterleavingDriver: MumboBackgroundTaskDriver, @unchecked Sendable {
            private let lock = NSLock()
            var endedIDs: [UInt64] = []
            var onDuringBegin: (() -> Void)?

            func beginTask(named name: String, onExpiration: @escaping @Sendable () -> Void) -> UInt64? {
                onDuringBegin?()
                return 42
            }

            func endTask(id: UInt64) {
                lock.lock()
                endedIDs.append(id)
                lock.unlock()
            }
        }

        let driver = InterleavingDriver()
        let ctrl = MumboReconnectBackgroundTaskController(driver: driver)
        driver.onDuringBegin = {
            // Simulate concurrent `end()` completing while `driver.beginTask` is executing.
            ctrl.end()
        }

        ctrl.begin()
        XCTAssertFalse(ctrl.isActive)
        XCTAssertNil(ctrl.activeTaskID)
        XCTAssertEqual(driver.endedIDs, [42])
    }

    // MARK: - Cross-Server Restore Isolation

    @MainActor
    func testSwitchingFromMutedServerAToUnsavedServerBResetsAudioIntent() async throws {
        var currentServerID = "srv-a"
        Issue324StubURLProtocol.handler = { [self] request in
            let path = request.url!.path
            if path.hasSuffix("/api/v1/server") {
                let json = """
                {"server_id":"\(currentServerID)","name":"Server \(currentServerID)","version":"1.0.0","protocol_version":"1","livekit_url":"wss://livekit.example.test","root_channel_id":"root","channel_count":1}
                """
                return (makeResponse(request, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let json = """
                {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}
                """
                return (makeResponse(request, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (makeResponse(request, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasSuffix("/api/v1/events") {
                return (makeResponse(request, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            if path.contains("/token") {
                let json = """
                {"url":"wss://livekit.example.test","token":"tok","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2099-01-01T00:00:00Z"}
                """
                return (makeResponse(request, status: 200), Data(json.utf8))
            }
            return (makeResponse(request, status: 404), Data(#"{}"#.utf8))
        }

        let clientFactory: @Sendable (URL) -> MumboAPIClient = { url in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Issue324StubURLProtocol.self]
            return MumboAPIClient(baseURL: url, session: URLSession(configuration: config))
        }

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: clientFactory
        )

        let bookmarkA = MumboServerBookmark(id: UUID(), name: "A", baseURLString: "https://server-a.example.test", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmarkA, autoJoinRoot: true)
        let keyA = try XCTUnwrap(store.currentServerKey)
        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)

        // Switch to Server B which has NO saved restore entry.
        currentServerID = "srv-b"
        let bookmarkB = MumboServerBookmark(id: UUID(), name: "B", baseURLString: "https://server-b.example.test", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmarkB, autoJoinRoot: true)
        let keyB = try XCTUnwrap(store.currentServerKey)

        XCTAssertFalse(store.isDeafened, "Server A deafen state must not leak to unsaved Server B")
        XCTAssertFalse(store.isMuted, "Server A mute state must not leak to unsaved Server B")
        XCTAssertFalse(transport.isDeafened)
        XCTAssertFalse(transport.isMuted)
        XCTAssertEqual(store.savedRestoreTarget(forServerKey: keyB, identity: "alice")?.wasMuted, false)
        XCTAssertEqual(store.savedRestoreTarget(forServerKey: keyB, identity: "alice")?.wasDeafened, false)
        // Server A intent must stay intact.
        XCTAssertEqual(store.savedRestoreTarget(forServerKey: keyA, identity: "alice")?.wasDeafened, true)
        XCTAssertEqual(store.savedRestoreTarget(forServerKey: keyA, identity: "alice")?.wasMuted, true)
    }
}
