import Foundation
#if canImport(Security)
import Security
#endif
import XCTest
@testable import MumboCore

private final class AuthMockURLProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SecureCredentialStoreTests: XCTestCase {
    private func makeSessionResponse(
        userID: String = "usr_alice_01",
        displayName: String = "Alice",
        username: String? = "alice",
        provider: AuthIdentityProvider = .local,
        refreshToken: String = "mbr_super_secret_refresh_001",
        accessToken: String = "mbs_super_secret_access_001",
        authMethod: String = "local_login"
    ) -> AuthSessionResponse {
        AuthSessionResponse(
            user: AuthUser(
                userID: userID,
                displayName: displayName,
                username: username,
                provider: provider,
                createdAt: "2026-12-25T00:00:00Z",
                updatedAt: "2026-12-25T00:00:00Z",
                lastSeenAt: "2026-12-25T00:00:00Z"
            ),
            accessToken: accessToken,
            accessExpiresAt: "2026-12-25T00:15:00Z",
            refreshToken: refreshToken,
            refreshExpiresAt: "2027-01-24T00:00:00Z",
            familyID: "fam_0123456789abcdef",
            authMethod: authMethod
        )
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.mumbo.tests.credentials.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func makeMockURLSession(
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> URLSession {
        AuthMockURLProtocol.lock.lock()
        AuthMockURLProtocol.handler = handler
        AuthMockURLProtocol.lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuthMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        AuthMockURLProtocol.lock.lock()
        AuthMockURLProtocol.handler = nil
        AuthMockURLProtocol.lock.unlock()
        super.tearDown()
    }

    func testCanonicalURLScopingPreventsMultiInstanceCollisions() throws {
        let store = MumboInMemoryCredentialStore()
        let s1 = try MumboStoredAuthSession(
            serverURL: "HTTPS://Voice.Example.COM:443/team/",
            response: makeSessionResponse(userID: "usr_team", refreshToken: "mbr_team_token"),
            roles: ["member"]
        )
        let s2 = try MumboStoredAuthSession(
            serverURL: "https://voice.example.com:8443/team",
            response: makeSessionResponse(userID: "usr_port8443", refreshToken: "mbr_8443_token"),
            roles: ["admin"]
        )
        let s3 = try MumboStoredAuthSession(
            serverURL: "https://voice.example.com/other",
            response: makeSessionResponse(userID: "usr_other", refreshToken: "mbr_other_token"),
            roles: ["moderator"]
        )

        try store.saveAuthSession(s1)
        try store.saveAuthSession(s2)
        try store.saveAuthSession(s3)

        // Equivalent URL (lowercased host, default port dropped, trailing slash trimmed) resolves s1.
        let loaded1 = try store.loadAuthSession(forServerURL: "https://voice.example.com/team")
        let loaded2 = try store.loadAuthSession(forServerURL: "https://voice.example.com:8443/team/")
        let loaded3 = try store.loadAuthSession(forServerURL: "https://voice.example.com/other")

        XCTAssertEqual(loaded1?.user.userID, "usr_team")
        XCTAssertEqual(loaded1?.refreshToken, "mbr_team_token")
        XCTAssertEqual(loaded2?.user.userID, "usr_port8443")
        XCTAssertEqual(loaded2?.refreshToken, "mbr_8443_token")
        XCTAssertEqual(loaded3?.user.userID, "usr_other")
        XCTAssertEqual(loaded3?.refreshToken, "mbr_other_token")

        // Deleting one scope leaves sibling instances on the same host untouched.
        try store.deleteAllSecrets(forServerURL: "https://voice.example.com/team")
        XCTAssertNil(try store.loadAuthSession(forServerURL: "https://voice.example.com/team"))
        XCTAssertNotNil(try store.loadAuthSession(forServerURL: "https://voice.example.com:8443/team"))
        XCTAssertNotNil(try store.loadAuthSession(forServerURL: "https://voice.example.com/other"))

        // Embedded userinfo rejected without echoing secret.
        XCTAssertThrowsError(try MumboCredentialKey(serverURL: "https://user:supersecret@voice.example.com", kind: .refreshToken)) { err in
            XCTAssertFalse(err.localizedDescription.contains("supersecret"))
        }

        // ServerURL normalizer helper matches canonicalKey.
        XCTAssertEqual(
            try MumboServerURLNormalizer.credentialScopeKey(baseURLString: "https://Voice.Example.COM:443/api/"),
            "https://voice.example.com/api"
        )
    }

    func testKeychainAttributesEnforceThisDeviceOnlyAndNoSync() throws {
        let keychain = MumboKeychainCredentialStore(service: "com.mumbo.test.service")
        let key = try MumboCredentialKey(serverURL: "https://voice.example.com:8443/ops", kind: .refreshToken)
        let attrs = keychain.makeWriteAttributes(value: Data("mbr_token".utf8), for: key)

        #if canImport(Security)
        XCTAssertEqual(attrs[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(attrs[kSecAttrService as String] as? String, "com.mumbo.test.service")
        XCTAssertEqual(attrs[kSecAttrAccount as String] as? String, "https://voice.example.com:8443/ops#refresh_token")
        XCTAssertEqual(
            attrs[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        XCTAssertEqual(attrs[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(
            MumboKeychainCredentialStore.mapStatus(errSecInteractionNotAllowed),
            .interactionNotAllowed
        )
        XCTAssertTrue(MumboCredentialStoreError.interactionNotAllowed.isTransientLock)
        #endif
    }

    func testZeroSecretsInDescriptionsUserDefaultsOrMCPSnapshots() throws {
        let secretRefresh = "mbr_never_leak_refresh_999"
        let secretAccess = "mbs_never_leak_access_888"
        let secretPassphrase = "passphrase_never_leak_777"

        let session = try MumboStoredAuthSession(
            serverURL: "https://voice.example.com/room",
            response: makeSessionResponse(
                userID: "usr_safe",
                refreshToken: secretRefresh,
                accessToken: secretAccess
            ),
            roles: ["speaker"]
        )

        let description = String(describing: session)
        let debugDescription = String(reflecting: session)
        XCTAssertFalse(description.contains(secretRefresh))
        XCTAssertFalse(description.contains(secretAccess))
        XCTAssertFalse(debugDescription.contains(secretRefresh))
        XCTAssertFalse(debugDescription.contains(secretAccess))

        let summaryData = try JSONEncoder().encode(session.redactedSummary())
        let summaryString = String(data: summaryData, encoding: .utf8)!
        XCTAssertFalse(summaryString.contains(secretRefresh))
        XCTAssertFalse(summaryString.contains(secretAccess))
        XCTAssertTrue(summaryString.contains("usr_safe"))
        XCTAssertTrue(summaryString.contains("speaker"))

        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credStore = MumboInMemoryCredentialStore()

        let store = MainActor.assumeIsolated {
            MumboSessionStore(
                voiceTransport: MockVoiceTransport(),
                userDefaults: defaults,
                credentialStore: credStore
            )
        }

        try MainActor.assumeIsolated {
            try store.saveAuthenticatedSession(
                makeSessionResponse(
                    userID: "usr_safe",
                    refreshToken: secretRefresh,
                    accessToken: secretAccess
                ),
                forServerURL: "https://voice.example.com/room",
                roles: ["speaker"]
            )
            try store.saveServerPassphrase(secretPassphrase, forServerURL: "https://voice.example.com/room")
        }

        let persistedDump = String(describing: defaults.dictionaryRepresentation())
        XCTAssertFalse(persistedDump.contains(secretRefresh))
        XCTAssertFalse(persistedDump.contains(secretAccess))
        XCTAssertFalse(persistedDump.contains(secretPassphrase))

        let snapshotString = MainActor.assumeIsolated {
            let controller = MumboSessionController(transport: MockVoiceTransport())
            controller.bind(to: store)
            let snap = controller.stateSnapshotJSON()
            let data = (try? JSONEncoder().encode(snap)) ?? Data()
            return String(data: data, encoding: .utf8) ?? ""
        }
        XCTAssertFalse(snapshotString.contains(secretRefresh))
        XCTAssertFalse(snapshotString.contains(secretAccess))
        XCTAssertFalse(snapshotString.contains(secretPassphrase))
    }

    @MainActor
    func testTransientKeychainLockPausesReconnectWithoutDowngradingIdentity() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credStore = MumboInMemoryCredentialStore()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore
        )

        let serverURL = "https://voice.example.com:8443/guild"
        let saved = try store.saveAuthenticatedSession(
            makeSessionResponse(
                userID: "usr_guild_leader",
                displayName: "Guild Leader",
                username: "leader",
                provider: .local,
                refreshToken: "mbr_guild_refresh_v1"
            ),
            forServerURL: serverURL,
            roles: ["admin", "moderator"]
        )
        XCTAssertFalse(saved.isGuest)
        XCTAssertEqual(saved.userID, "usr_guild_leader")
        XCTAssertEqual(saved.roles, ["admin", "moderator"])

        // Simulate transient Keychain lock (`errSecInteractionNotAllowed`).
        credStore.simulatedReadError = .interactionNotAllowed
        let lockedOutcome = store.restoreSessionForReconnect(serverURL: serverURL)
        guard case let .deferredKeychainLocked(cached) = lockedOutcome else {
            return XCTFail("Expected deferredKeychainLocked, got \(lockedOutcome)")
        }
        XCTAssertEqual(cached?.userID, "usr_guild_leader")
        XCTAssertEqual(cached?.isGuest, false)
        XCTAssertEqual(cached?.isCredentialStoreLocked, true)
        XCTAssertTrue(store.isCredentialStoreLocked)
        XCTAssertEqual(store.resolvedIdentity?.userID, "usr_guild_leader")
        XCTAssertEqual(store.resolvedIdentity?.isGuest, false)

        // Refresh during transient lock must also pause and preserve identity.
        let lockedRefresh = await store.refreshAuthenticatedSessionForReconnect(serverURL: serverURL)
        guard case let .deferredKeychainLocked(refreshCached) = lockedRefresh else {
            return XCTFail("Expected deferredKeychainLocked on refresh, got \(lockedRefresh)")
        }
        XCTAssertEqual(refreshCached?.userID, "usr_guild_leader")
        XCTAssertEqual(store.resolvedIdentity?.isGuest, false)

        // Once unlocked, reconnect resolves the original identity cleanly.
        credStore.simulatedReadError = nil
        let unlockedOutcome = store.restoreSessionForReconnect(serverURL: serverURL)
        guard case let .resolved(session, summary) = unlockedOutcome else {
            return XCTFail("Expected resolved after unlock, got \(unlockedOutcome)")
        }
        XCTAssertEqual(session.refreshToken, "mbr_guild_refresh_v1")
        XCTAssertEqual(summary.userID, "usr_guild_leader")
        XCTAssertFalse(summary.isCredentialStoreLocked)
        XCTAssertFalse(store.isCredentialStoreLocked)
    }

    func testRecoveryMachinePausesOnCredentialStoreLockAndResumes() {
        XCTAssertFalse(MumboDisconnectReason.credentialStoreLocked.isRetryable)
        XCTAssertFalse(MumboDisconnectReason.credentialStoreLocked.isTerminalStop)
        XCTAssertTrue(MumboDisconnectReason.credentialStoreLocked.isDeferredForCredentialUnlock)
        XCTAssertNotNil(MumboDisconnectReason.credentialStoreLocked.userFacingMessage)

        var machine = MumboConnectionRecoveryMachine(policy: .default)
        guard case let .attemptConnect(_, gen1) = machine.beginConnect() else {
            return XCTFail("Expected attemptConnect")
        }
        _ = machine.didConnect(roomName: "mumbo-root", generation: gen1)

        let pauseEffect = machine.didDisconnect(
            reason: .credentialStoreLocked,
            generation: machine.currentGeneration
        )
        XCTAssertEqual(pauseEffect, .pauseForCredentialUnlock)
        XCTAssertEqual(
            machine.state,
            .pausedCredentialLocked(generation: machine.currentGeneration)
        )

        let resumeEffect = machine.credentialStoreUnlocked(isNetworkAvailable: true)
        guard case .attemptConnect = resumeEffect else {
            return XCTFail("Expected attemptConnect when unlocking after token-refresh pause, got \(resumeEffect)")
        }
    }

    @MainActor
    func testSessionControllerPreservesIdentityWhilePausedForKeychainLock() async throws {
        let controller = MumboSessionController(transport: MockVoiceTransport())
        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "eyJ.secret.jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "usr_guild_leader",
            displayName: "Guild Leader",
            expiresAt: "2027-01-01T00:00:00Z"
        )
        try await controller.connect(using: join)
        XCTAssertEqual(controller.identity, "usr_guild_leader")
        XCTAssertTrue(controller.hasCachedJoinToken)

        controller.handleTransportDisconnected(reason: .credentialStoreLocked)
        XCTAssertEqual(controller.identity, "usr_guild_leader")
        XCTAssertNotNil(controller.restoreTarget)
        XCTAssertTrue(controller.hasCachedJoinToken)
        XCTAssertTrue(
            controller.eventLog.contains(where: { $0.type == "media_paused_credential_locked" })
        )
        let eventDump = String(describing: controller.eventLog)
        XCTAssertFalse(eventDump.contains("eyJ.secret.jwt"))
    }

    @MainActor
    func testLogoutRevokesRefreshTokenAndWipesScopedKeychainEntries() async throws {
        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var logoutCalled = false
            var authHeader: String?
            var bodyRefreshToken: String?

            func record(path: String, auth: String?, body: Data?) {
                lock.lock()
                defer { lock.unlock() }
                if path.hasSuffix("/api/v1/auth/logout") {
                    logoutCalled = true
                    authHeader = auth
                    if let body,
                       let decoded = try? JSONDecoder().decode(AuthLogoutRequest.self, from: body) {
                        bodyRefreshToken = decoded.refreshToken
                    }
                }
            }
        }

        let recorder = RequestRecorder()
        let urlSession = makeMockURLSession { req in
            let path = req.url?.path ?? ""
            var bodyData = req.httpBody
            if bodyData == nil, let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                let bufferSize = 1024
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate() }
                while stream.hasBytesAvailable {
                    let read = stream.read(buffer, maxLength: bufferSize)
                    if read > 0 { data.append(buffer, count: read) } else { break }
                }
                bodyData = data
            }
            recorder.record(
                path: path,
                auth: req.value(forHTTPHeaderField: "Authorization"),
                body: bodyData
            )

            let payload: Data
            if path.hasSuffix("/api/v1/server") {
                payload = """
                {"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
            } else if path.hasSuffix("/api/v1/channels") {
                payload = """
                {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z"}]}
                """.data(using: .utf8)!
            } else if path.hasSuffix("/api/v1/presence") {
                payload = #"{"participants":[]}"#.data(using: .utf8)!
            } else if path.hasSuffix("/api/v1/auth/logout") {
                payload = #"{}"#.data(using: .utf8)!
            } else {
                payload = #"{}"#.data(using: .utf8)!
            }
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, payload)
        }

        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credStore = MumboInMemoryCredentialStore()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore,
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: urlSession) }
        )

        let bookmark = MumboServerBookmark(
            name: "Alpha",
            baseURLString: "https://voice.example.com:8443/alpha",
            identity: "alice",
            displayName: "Alice"
        )
        let savedOther = try MumboStoredAuthSession(
            serverURL: "https://voice.example.com:8443/beta",
            response: makeSessionResponse(userID: "usr_beta", refreshToken: "mbr_beta_keep")
        )
        try credStore.saveAuthSession(savedOther)
        try store.saveAuthenticatedSession(
            makeSessionResponse(
                userID: "usr_alpha",
                refreshToken: "mbr_alpha_revoke",
                accessToken: "mbs_alpha_access"
            ),
            forServerURL: bookmark.baseURLString,
            roles: ["member"]
        )
        try store.saveServerPassphrase("alpha-passphrase", forServerURL: bookmark.baseURLString)

        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertEqual(store.resolvedIdentity?.userID, "usr_alpha")
        XCTAssertEqual(store.resolvedIdentity?.roles, ["member"])

        await store.logoutAndClearCredentials()

        XCTAssertTrue(recorder.logoutCalled)
        XCTAssertEqual(recorder.authHeader, "Bearer mbs_alpha_access")
        XCTAssertEqual(recorder.bodyRefreshToken, "mbr_alpha_revoke")
        XCTAssertNil(try credStore.loadAuthSession(forServerURL: bookmark.baseURLString))
        XCTAssertNil(try credStore.loadServerPassphrase(forServerURL: bookmark.baseURLString))
        XCTAssertNil(store.resolvedIdentity)
        XCTAssertFalse(store.isConnectedToServer)

        // Sibling instance on the same host:port with different path prefix stays intact.
        XCTAssertEqual(
            try credStore.loadAuthSession(forServerURL: "https://voice.example.com:8443/beta")?.refreshToken,
            "mbr_beta_keep"
        )
    }

    @MainActor
    func testJoinChannelBlockedWhenCredentialStoreLockedNeverSendsAnonymousRequest() async throws {
        final class TokenRequestSpy: @unchecked Sendable {
            private let lock = NSLock()
            var tokenRequestCount = 0

            func record(path: String) {
                lock.lock()
                defer { lock.unlock() }
                if path.contains("/token") {
                    tokenRequestCount += 1
                }
            }
        }

        let spy = TokenRequestSpy()
        let urlSession = makeMockURLSession { req in
            let path = req.url?.path ?? ""
            spy.record(path: path)
            let payload: Data
            if path.hasSuffix("/api/v1/server") {
                payload = """
                {"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
            } else if path.hasSuffix("/api/v1/channels") {
                payload = """
                {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z"}]}
                """.data(using: .utf8)!
            } else if path.hasSuffix("/api/v1/presence") {
                payload = #"{"participants":[]}"#.data(using: .utf8)!
            } else {
                payload = #"{}"#.data(using: .utf8)!
            }
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, payload)
        }

        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credStore = MumboInMemoryCredentialStore()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore,
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: urlSession) }
        )

        let bookmark = MumboServerBookmark(
            name: "Alpha",
            baseURLString: "https://voice.example.com:8443/alpha",
            identity: "alice",
            displayName: "Alice"
        )
        credStore.simulatedReadError = .interactionNotAllowed
        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertTrue(store.isCredentialStoreLocked)

        let rootChannel = try XCTUnwrap(store.channels.first)
        await store.joinChannel(rootChannel)
        XCTAssertEqual(spy.tokenRequestCount, 0)
        XCTAssertNil(store.activeChannelID)
    }

    @MainActor
    func testLogoutWhileCredentialStoreLockedReportsPendingLocalWipe() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credStore = MumboInMemoryCredentialStore()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore
        )

        let url = "https://voice.example.com:8443/locked"
        try store.saveAuthenticatedSession(
            makeSessionResponse(userID: "usr_locked", refreshToken: "mbr_locked"),
            forServerURL: url
        )
        credStore.simulatedDeleteError = .interactionNotAllowed
        await store.logoutAndClearCredentials(forServerURL: url)

        XCTAssertTrue(store.isCredentialStoreLocked)
        XCTAssertNil(store.resolvedIdentity)
        XCTAssertTrue(store.toast?.message.contains("pending unlock") == true)
    }

    func testIdentityCacheRejectsUnnormalizableURL() {
        var cache = MumboResolvedIdentityCache()
        let bad = MumboResolvedIdentitySummary(
            canonicalServerURL: "https://user:secret@voice.example.com",
            userID: "usr_bad",
            displayName: "Bad",
            provider: .local,
            authMethod: "local_login"
        )
        XCTAssertFalse(cache.store(bad))
        XCTAssertTrue(cache.allSummaries.isEmpty)
    }
}
