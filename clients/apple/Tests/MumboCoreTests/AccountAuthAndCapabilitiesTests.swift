import Foundation
import XCTest
@testable import MumboCore

private final class AccountAuthMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let query: String?
        let authorization: String?
        let body: Data?
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var recorded: [RecordedRequest] = []

    static func install(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        self.handler = handler
        self.recorded = []
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        self.handler = nil
        self.recorded = []
        lock.unlock()
    }

    static func requests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let httpBody = request.httpBody {
            return httpBody
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }

    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        let record = RecordedRequest(
            method: req.httpMethod ?? "",
            path: req.url?.path ?? "",
            query: req.url?.query,
            authorization: req.value(forHTTPHeaderField: "Authorization"),
            body: Self.readBody(from: req)
        )
        Self.lock.lock()
        Self.recorded.append(record)
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (response, data) = try currentHandler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

private actor SSECapture {
    var tokens: [String?] = []
    func record(_ token: String?) { tokens.append(token) }
    func snapshot() -> [String?] { tokens }
}

final class AccountAuthAndCapabilitiesTests: XCTestCase {
    private let baseURL = URL(string: "https://mumbo.example.test")!

    override func tearDown() {
        AccountAuthMockURLProtocol.reset()
        super.tearDown()
    }

    private func makeHTTPResponse(for request: URLRequest, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url ?? baseURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private func makeMockClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountAuthMockURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    @MainActor
    private func makeStore(
        credentialStore: (any MumboSecureCredentialStore)? = nil,
        sseCapture: SSECapture? = nil,
        nowProvider: @escaping @Sendable () -> Date = { ISO8601DateFormatter().date(from: "2026-12-28T00:30:00Z")! }
    ) -> (MumboSessionStore, String) {
        let suite = "com.mumbo.tests.account-auth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let client = makeMockClient()
        let streamFactory: @Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error> = { _, _, bearer in
            AsyncThrowingStream { continuation in
                if let sseCapture {
                    Task { await sseCapture.record(bearer) }
                }
                continuation.onTermination = { _ in }
            }
        }
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credentialStore ?? MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            authenticatedEventStreamFactory: streamFactory,
            apiClientFactory: { _ in client },
            nowProvider: nowProvider,
            typingHeartbeatInterval: .seconds(60),
            typingIdleTimeout: .seconds(60)
        )
        return (store, suite)
    }

    private func serverInfoJSON(
        authMode: String? = "optional",
        allowLocalAccounts: Bool? = true,
        guestDirectMessages: Bool? = true,
        adminAPIAvailable: Bool? = true
    ) -> Data {
        var obj: [String: Any] = [
            "server_id": "srv_test_1",
            "name": "Test Server",
            "version": "1.0.0",
            "protocol_version": "1",
            "livekit_url": "wss://lk.example.test",
            "root_channel_id": "root",
            "channel_count": 2
        ]
        if let authMode { obj["auth_mode"] = authMode }
        if let allowLocalAccounts { obj["allow_local_accounts"] = allowLocalAccounts }
        if let guestDirectMessages { obj["guest_direct_messages"] = guestDirectMessages }
        if let adminAPIAvailable { obj["admin_api_available"] = adminAPIAvailable }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func authSessionJSON(
        userID: String = "usr_alice_42",
        displayName: String = "Alice Account",
        username: String? = "alice",
        provider: String = "local",
        accessToken: String = "mbs_access_secret_999",
        refreshToken: String = "mbr_refresh_secret_999",
        authMethod: String = "local_login"
    ) -> Data {
        var user: [String: Any] = [
            "user_id": userID,
            "display_name": displayName,
            "provider": provider,
            "external_identities": [],
            "created_at": "2026-12-28T00:00:00Z",
            "updated_at": "2026-12-28T00:00:00Z",
            "last_seen_at": "2026-12-28T00:00:00Z"
        ]
        if let username { user["username"] = username }
        let payload: [String: Any] = [
            "user": user,
            "access_token": accessToken,
            "access_expires_at": "2026-12-28T01:00:00Z",
            "refresh_token": refreshToken,
            "refresh_expires_at": "2027-01-28T00:00:00Z",
            "family_id": "fam_test_1",
            "auth_method": authMethod
        ]
        return try! JSONSerialization.data(withJSONObject: payload)
    }

    private func channelsJSON() -> Data {
        Data(#"{"channels":[{"id":"root","name":"Lobby","description":"","parent_id":null,"room_name":"room-root","position":0,"max_users":0,"created_at":"2026-12-28T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false,"manage_messages":false,"create_invite":false}}]}"#.utf8)
    }

    private func joinTokenJSON(token: String, identity: String, displayName: String) -> Data {
        let obj: [String: Any] = [
            "url": "wss://lk.example.test",
            "token": token,
            "channel_id": "root",
            "room_name": "room-root",
            "identity": identity,
            "display_name": displayName,
            "expires_at": "2026-12-29T01:00:00Z"
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func serverMessageJSON(
        id: String,
        seq: UInt64,
        clientMsgID: String,
        scope: String,
        channelID: String?,
        senderID: String,
        senderName: String,
        recipientID: String?,
        body: String,
        isDelete: Bool = false
    ) -> Data {
        var msg: [String: Any] = [
            "id": id,
            "seq": seq,
            "client_msg_id": clientMsgID,
            "scope": scope,
            "sender_identity": senderID,
            "sender_display_name": senderName,
            "body": body,
            "format": "plain",
            "created_at": "2026-12-28T00:05:00Z"
        ]
        if let channelID { msg["channel_id"] = channelID }
        if let recipientID { msg["recipient_identity"] = recipientID }
        if isDelete {
            msg["deleted_at"] = "2026-12-28T00:06:00Z"
            return try! JSONSerialization.data(withJSONObject: [
                "message": msg,
                "deleted": true,
                "already_deleted": false
            ])
        }
        return try! JSONSerialization.data(withJSONObject: [
            "message": msg,
            "deduplicated": false
        ])
    }

    private func readJSONObject(_ data: Data?) -> [String: Any] {
        guard let data else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: - 1. MumboServerInfo tri-state capability decoding

    func testServerInfoDecodesAllAuthCapabilitiesAndPreservesNilForOlderServers() throws {
        let modes = ["optional", "required", "passphrase", "invite_only"]
        for mode in modes {
            for flag in [true, false] {
                let data = serverInfoJSON(
                    authMode: mode,
                    allowLocalAccounts: flag,
                    guestDirectMessages: !flag,
                    adminAPIAvailable: flag
                )
                let decoded = try JSONDecoder().decode(MumboServerInfo.self, from: data)
                XCTAssertEqual(decoded.authMode, mode)
                XCTAssertEqual(decoded.normalizedAuthMode, mode)
                XCTAssertEqual(decoded.allowLocalAccounts, flag)
                XCTAssertEqual(decoded.guestDirectMessages, !flag)
                XCTAssertEqual(decoded.adminAPIAvailable, flag)
                XCTAssertEqual(decoded.areLocalAccountsExplicitlyDisabled, !flag)
                XCTAssertEqual(decoded.areGuestDirectMessagesExplicitlyDisabled, flag)
                XCTAssertEqual(decoded.isAdminAPIExplicitlyUnavailable, !flag)
            }
        }

        let legacyJSON = serverInfoJSON(
            authMode: nil,
            allowLocalAccounts: nil,
            guestDirectMessages: nil,
            adminAPIAvailable: nil
        )
        let legacy = try JSONDecoder().decode(MumboServerInfo.self, from: legacyJSON)
        XCTAssertNil(legacy.authMode)
        XCTAssertNil(legacy.allowLocalAccounts)
        XCTAssertNil(legacy.guestDirectMessages)
        XCTAssertNil(legacy.adminAPIAvailable)
        XCTAssertFalse(legacy.areLocalAccountsExplicitlyDisabled)
        XCTAssertFalse(legacy.areGuestDirectMessagesExplicitlyDisabled)
        XCTAssertFalse(legacy.isAdminAPIExplicitlyUnavailable)
    }

    // MARK: - 2. Auth session modes, validation & error mapping

    func testAuthValidationAndErrorCodeMappingRedactSecrets() {
        XCTAssertNil(MumboAccountAuthValidation.validateUsername("alice_01.dev-test"))
        XCTAssertNotNil(MumboAccountAuthValidation.validateUsername("ab"))
        XCTAssertNotNil(MumboAccountAuthValidation.validateUsername(String(repeating: "a", count: 65)))
        XCTAssertNotNil(MumboAccountAuthValidation.validateUsername("alice@example"))
        XCTAssertNil(MumboAccountAuthValidation.validateRegistrationPassword("12345678"))
        XCTAssertNotNil(MumboAccountAuthValidation.validateRegistrationPassword("short"))
        XCTAssertNotNil(MumboAccountAuthValidation.validateRegistrationPassword(String(repeating: "p", count: 129)))

        let secret = "super-secret-value-xyz"
        let cases: [(Int, String, String)] = [
            (401, "invalid_credentials", "Invalid username or password."),
            (409, "username_taken", "That username is already taken."),
            (403, "invalid_invite", "The invite code is invalid."),
            (403, "invite_required", "An invite code is required for this server."),
            (403, "invite_expired", "This invite code has expired."),
            (403, "invite_revoked", "This invite code has been revoked."),
            (403, "invite_exhausted", "This invite code has reached its usage limit."),
            (403, "local_accounts_disabled", "Local accounts are disabled on this server."),
            (403, "passphrase_required", "A server passphrase is required."),
            (403, "invalid_passphrase", "The server passphrase is incorrect."),
            (400, "invalid_request", "Please check your details and try again."),
            (400, "invalid_input", "Please check your details and try again."),
            (429, "rate_limited", "Too many attempts. Please wait and try again."),
            (503, "auth_unavailable", "Authentication is temporarily unavailable on this server."),
            (501, "federation_not_implemented", "External sign-in is not supported on this server."),
            (401, "unauthorized", "Your session is not authorized. Please sign in again."),
            (500, "internal_error", "Authentication failed (HTTP 500).")
        ]

        for (status, code, expected) in cases {
            let err = MumboAPIError.httpError(statusCode: status, code: code, message: "echoed \(secret)")
            let mapped = MumboAccountAuthErrorMapper.userMessage(for: err)
            XCTAssertEqual(mapped, expected, "Mismatch for code \(code)")
            XCTAssertFalse(mapped.contains(secret))
        }
    }

    func testAllFourAuthSessionModesEncodeExpectedPayloads() async throws {
        let client = makeMockClient()
        AccountAuthMockURLProtocol.install { request in
            (self.makeHTTPResponse(for: request), self.authSessionJSON())
        }

        let requests: [AuthSessionRequest] = [
            AuthSessionRequest(mode: "local_login", displayName: "Alice", username: "alice", password: "password123"),
            AuthSessionRequest(mode: "local_register", displayName: "Alice", inviteCode: "mbi_123", username: "alice", password: "password123"),
            AuthSessionRequest(mode: "invite", displayName: "Guest Alice", inviteCode: "mbi_456"),
            AuthSessionRequest(mode: "passphrase", displayName: "Pass Alice", passphrase: "correct horse")
        ]

        for req in requests {
            _ = try await client.createAuthSession(req)
        }

        let recorded = AccountAuthMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 4)
        for (idx, req) in requests.enumerated() {
            XCTAssertEqual(recorded[idx].method, "POST")
            XCTAssertEqual(recorded[idx].path, "/api/v1/auth/session")
            let body = readJSONObject(recorded[idx].body)
            XCTAssertEqual(body["mode"] as? String, req.mode)
        }
        XCTAssertEqual(readJSONObject(recorded[1].body)["invite_code"] as? String, "mbi_123")
        XCTAssertEqual(readJSONObject(recorded[2].body)["invite_code"] as? String, "mbi_456")
        XCTAssertEqual(readJSONObject(recorded[3].body)["passphrase"] as? String, "correct horse")
    }

    // MARK: - 3. Post-sign-in immediate re-mint, SSE restart, DM reload & effectiveLocalIdentity

    @MainActor
    func testAuthenticateSessionWhileJoinedRemintsWithBearerRestartsSSEAndReloadsDMs() async throws {
        let sseCapture = SSECapture()
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore, sseCapture: sseCapture)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let authAccess = "mbs_live_access_token_777"
        let authRefresh = "mbr_live_refresh_token_888"

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                return (self.makeHTTPResponse(for: request), self.serverInfoJSON(guestDirectMessages: false))
            }
            if path == "/api/v1/channels" {
                return (self.makeHTTPResponse(for: request), self.channelsJSON())
            }
            if path == "/api/v1/presence" {
                return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8))
            }
            if path == "/api/v1/channels/root/token" {
                let isAuth = request.value(forHTTPHeaderField: "Authorization") == "Bearer \(authAccess)"
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(
                        token: isAuth ? "jwt_auth_usr_alice" : "jwt_guest_alice",
                        identity: isAuth ? "usr_alice_42" : "guest-alice",
                        displayName: isAuth ? "Alice Account" : "Guest Alice"
                    )
                )
            }
            if path == "/api/v1/auth/session" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(
                        userID: "usr_alice_42",
                        displayName: "Alice Account",
                        accessToken: authAccess,
                        refreshToken: authRefresh
                    )
                )
            }
            if path == "/api/v1/direct-messages" {
                return (
                    self.makeHTTPResponse(for: request),
                    Data(#"{"conversations":[{"peer_identity":"usr_bob","peer_display_name":"Bob","last_message_id":"dm_1","last_message_seq":1,"last_message_preview":"Hi","last_message_sender_identity":"usr_bob","last_message_at":"2026-12-28T00:05:00Z","unread_count":1}]}"#.utf8)
                )
            }
            if path == "/api/v1/direct-messages/usr_bob" {
                return (self.makeHTTPResponse(for: request), Data(#"{"messages":[],"has_more":false}"#.utf8))
            }
            if path == "/api/v1/channels/root/messages" && request.httpMethod == "GET" {
                return (self.makeHTTPResponse(for: request), Data(#"{"messages":[],"has_more":false}"#.utf8))
            }
            if path == "/api/v1/channels/root/messages" && request.httpMethod == "POST" {
                let body = self.readJSONObject(request.httpBody ?? Self.readStreamBody(request))
                let clientMsgID = body["client_msg_id"] as? String ?? "c1"
                let text = body["body"] as? String ?? ""
                return (
                    self.makeHTTPResponse(for: request, status: 201),
                    self.serverMessageJSON(
                        id: "msg_1",
                        seq: 1,
                        clientMsgID: clientMsgID,
                        scope: "channel",
                        channelID: "root",
                        senderID: body["sender_identity"] as? String ?? "",
                        senderName: body["sender_display_name"] as? String ?? "",
                        recipientID: nil,
                        body: text
                    )
                )
            }
            if path == "/api/v1/channels/root/messages/msg_1" && request.httpMethod == "PATCH" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.serverMessageJSON(
                        id: "msg_1",
                        seq: 1,
                        clientMsgID: "c1",
                        scope: "channel",
                        channelID: "root",
                        senderID: "usr_alice_42",
                        senderName: "Alice Account",
                        recipientID: nil,
                        body: "edited"
                    )
                )
            }
            if path == "/api/v1/channels/root/messages/msg_1" && request.httpMethod == "DELETE" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.serverMessageJSON(
                        id: "msg_1",
                        seq: 1,
                        clientMsgID: "c1",
                        scope: "channel",
                        channelID: "root",
                        senderID: "usr_alice_42",
                        senderName: "Alice Account",
                        recipientID: nil,
                        body: "",
                        isDelete: true
                    )
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: "guest-alice",
            displayName: "Guest Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.effectiveLocalIdentity, "guest-alice")
        XCTAssertEqual(store.activeJoinTokenIdentity, "guest-alice")
        XCTAssertFalse(store.isSignedInToServerAccount)

        store.setFocusedDirectPeer("usr_bob")
        let summary = try await store.authenticateSession(
            request: AuthSessionRequest(mode: "local_login", username: "alice", password: "password123")
        )
        XCTAssertEqual(summary.userID, "usr_alice_42")
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_alice_42")
        XCTAssertEqual(store.effectiveLocalDisplayName, "Alice Account")
        XCTAssertEqual(store.activeJoinTokenIdentity, "usr_alice_42")
        XCTAssertTrue(store.isSignedInToServerAccount)
        XCTAssertEqual(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString)?.refreshToken, authRefresh)

        let recorded = AccountAuthMockURLProtocol.requests()
        let tokenRequests = recorded.filter { $0.path == "/api/v1/channels/root/token" }
        XCTAssertGreaterThanOrEqual(tokenRequests.count, 2)
        XCTAssertEqual(tokenRequests.last?.authorization, "Bearer \(authAccess)")

        let dmInboxRequests = recorded.filter { $0.path == "/api/v1/direct-messages" && $0.authorization == "Bearer jwt_auth_usr_alice" }
        XCTAssertFalse(dmInboxRequests.isEmpty)
        let dmThreadRequests = recorded.filter { $0.path == "/api/v1/direct-messages/usr_bob" && $0.authorization == "Bearer jwt_auth_usr_alice" }
        XCTAssertFalse(dmThreadRequests.isEmpty)

        // Allow async SSE capture tasks to flush and confirm restart used the new auth join token.
        try await Task.sleep(for: .milliseconds(30))
        let sseTokens = await sseCapture.snapshot()
        XCTAssertTrue(sseTokens.contains("jwt_auth_usr_alice"))

        // Outbound channel message uses effectiveLocalIdentity ("usr_alice_42") instead of bookmark ("guest-alice").
        let sent = await store.sendChatMessage("hello world", channelID: "root")
        XCTAssertTrue(sent)
        let postMsg = AccountAuthMockURLProtocol.requests().last { $0.path == "/api/v1/channels/root/messages" && $0.method == "POST" }
        XCTAssertEqual(readJSONObject(postMsg?.body)["sender_identity"] as? String, "usr_alice_42")
        XCTAssertEqual(readJSONObject(postMsg?.body)["sender_display_name"] as? String, "Alice Account")

        // Edit & delete permission checks match usr_alice_42, not bookmark identity.
        guard let msg = store.chatMessages(for: "root").first else {
            return XCTFail("Expected sent message")
        }
        XCTAssertTrue(store.canDeleteChannelMessage(msg, in: "root"))
        let edited = await store.editChannelMessage(messageID: "msg_1", channelID: "root", body: "edited")
        XCTAssertTrue(edited)
        let deleted = await store.deleteChannelMessage(messageID: "msg_1", channelID: "root")
        XCTAssertTrue(deleted)

        // Mention candidates exclude effectiveLocalIdentity ("usr_alice_42").
        XCTAssertFalse(
            store.mentionCandidates(for: "root", isDirectMessage: false)
                .contains { $0.identity == "usr_alice_42" }
        )
        XCTAssertFalse(store.shouldSuppressMessage(from: "usr_alice_42"))
    }

    @MainActor
    func testEffectiveLocalIdentityPrecedenceOrder() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            return (self.makeHTTPResponse(for: request), Data(#"{"messages":[]}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest 1"),
            autoJoinRoot: false
        )

        // 3. Guest bookmark fallback
        XCTAssertEqual(store.effectiveLocalIdentity, "guest-1")

        // 2. Signed-in user ID overrides guest bookmark
        let session = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON(userID: "usr_2"))
        try store.saveAuthenticatedSession(session, forServerURL: baseURL.absoluteString)
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_2")

        // 1. Server-confirmed join token identity takes highest precedence
        store.setActiveJoinToken("jwt_server_bound", identity: "usr_confirmed_1")
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_confirmed_1")

        // Clearing activeJoinToken clears activeJoinTokenIdentity and falls back cleanly to signed-in userID
        store.setActiveJoinToken(nil)
        XCTAssertNil(store.activeJoinTokenIdentity)
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_2")
    }

    @MainActor
    func testDirectMessageActionsTypingAndUnreadSelfCheckUseEffectiveLocalIdentity() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let peer = "usr_bob_99"
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/channels/root/token" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(token: "jwt_auth_alice", identity: "usr_alice_42", displayName: "Alice Account")
                )
            }
            if path == "/api/v1/direct-messages/\(peer)" && request.httpMethod == "POST" {
                let body = self.readJSONObject(request.httpBody ?? Self.readStreamBody(request))
                return (
                    self.makeHTTPResponse(for: request, status: 201),
                    self.serverMessageJSON(
                        id: "dm_1",
                        seq: 1,
                        clientMsgID: body["client_msg_id"] as? String ?? "c_dm",
                        scope: "direct",
                        channelID: nil,
                        senderID: body["sender_identity"] as? String ?? "",
                        senderName: body["sender_display_name"] as? String ?? "",
                        recipientID: peer,
                        body: body["body"] as? String ?? ""
                    )
                )
            }
            if path == "/api/v1/direct-messages/\(peer)/messages/dm_1" && request.httpMethod == "PATCH" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.serverMessageJSON(
                        id: "dm_1",
                        seq: 1,
                        clientMsgID: "c_dm",
                        scope: "direct",
                        channelID: nil,
                        senderID: "usr_alice_42",
                        senderName: "Alice Account",
                        recipientID: peer,
                        body: "dm edited"
                    )
                )
            }
            if path == "/api/v1/direct-messages/\(peer)/messages/dm_1" && request.httpMethod == "DELETE" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.serverMessageJSON(
                        id: "dm_1",
                        seq: 1,
                        clientMsgID: "c_dm",
                        scope: "direct",
                        channelID: nil,
                        senderID: "usr_alice_42",
                        senderName: "Alice Account",
                        recipientID: peer,
                        body: "",
                        isDelete: true
                    )
                )
            }
            if path.contains("/reactions") {
                return (
                    self.makeHTTPResponse(for: request),
                    Data(#"{"message_id":"dm_1","scope":"direct","emoji":"👍","count":1,"action":"added","changed":true,"reactions":[{"emoji":"👍","count":1,"reacted_by_me":true}]}"#.utf8)
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let session = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON(userID: "usr_alice_42"))
        try store.saveAuthenticatedSession(session, forServerURL: baseURL.absoluteString)
        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest 1"),
            autoJoinRoot: true
        )

        let sentDM = await store.sendDirectMessage(to: peer, displayName: "Bob", body: "dm hi")
        XCTAssertTrue(sentDM)
        let dmPost = AccountAuthMockURLProtocol.requests().last { $0.path == "/api/v1/direct-messages/\(peer)" && $0.method == "POST" }
        XCTAssertEqual(readJSONObject(dmPost?.body)["sender_identity"] as? String, "usr_alice_42")
        XCTAssertEqual(store.unreadCount(forDirectPeer: peer), 0)

        let reacted = await store.toggleDirectReaction(peerIdentity: peer, messageID: "dm_1", emoji: "👍")
        XCTAssertTrue(reacted)
        let edited = await store.editDirectMessage(peerIdentity: peer, messageID: "dm_1", body: "dm edited")
        XCTAssertTrue(edited)
        let deleted = await store.deleteDirectMessage(peerIdentity: peer, messageID: "dm_1")
        XCTAssertTrue(deleted)
    }

    // MARK: - 4. Refresh, /auth/me, Keychain lock & logout lifecycle

    @MainActor
    func testValidateAuthMeAndRefreshPersistToKeychainWithoutDowngradingLockedSession() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let oldAccess = "mbs_old_access_001"
        let oldRefresh = "mbr_old_refresh_001"
        let rotatedAccess = "mbs_rotated_access_002"
        let rotatedRefresh = "mbr_rotated_refresh_002"

        var meStatus = 401
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/auth/me" {
                if meStatus == 401 {
                    return (self.makeHTTPResponse(for: request, status: 401), Data(#"{"error":{"code":"unauthorized","message":"expired"}}"#.utf8))
                }
                return (
                    self.makeHTTPResponse(for: request),
                    Data(#"{"user":{"user_id":"usr_alice_42","display_name":"Alice Hydrated","username":"alice","provider":"local","created_at":"2026-12-28T00:00:00Z","updated_at":"2026-12-28T00:10:00Z","last_seen_at":"2026-12-28T00:10:00Z"},"family_id":"fam_test_1","access_expires_at":"2026-12-28T02:00:00Z","auth_method":"local_login"}"#.utf8)
                )
            }
            if path == "/api/v1/auth/refresh" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(
                        userID: "usr_alice_42",
                        displayName: "Alice Rotated",
                        accessToken: rotatedAccess,
                        refreshToken: rotatedRefresh
                    )
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        let initial = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(accessToken: oldAccess, refreshToken: oldRefresh)
        )
        try store.saveAuthenticatedSession(initial, forServerURL: baseURL.absoluteString)
        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: false
        )

        // 1. /me returns 401 -> rotates via /refresh and persists new tokens in Keychain.
        let rotatedOutcome = await store.validateAuthenticatedSession()
        guard case let .resolved(rotatedSession, rotatedSummary) = rotatedOutcome else {
            return XCTFail("Expected resolved outcome after refresh rotation")
        }
        XCTAssertEqual(rotatedSession.refreshToken, rotatedRefresh)
        XCTAssertEqual(rotatedSummary.displayName, "Alice Rotated")
        XCTAssertEqual(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString)?.accessToken, rotatedAccess)

        // 2. /me succeeds -> hydrates updated display name into Keychain & resolvedIdentity.
        meStatus = 200
        let hydratedOutcome = await store.validateAuthenticatedSession()
        guard case let .resolved(_, hydratedSummary) = hydratedOutcome else {
            return XCTFail("Expected resolved outcome from /auth/me")
        }
        XCTAssertEqual(hydratedSummary.displayName, "Alice Hydrated")
        XCTAssertEqual(store.resolvedIdentity?.displayName, "Alice Hydrated")

        // 3. Transient Keychain lock preserves cached identity and NEVER downgrades to Guest.
        credStore.simulatedReadError = .interactionNotAllowed
        let lockedOutcome = await store.validateAuthenticatedSession()
        guard case let .deferredKeychainLocked(cached) = lockedOutcome else {
            return XCTFail("Expected deferredKeychainLocked outcome")
        }
        XCTAssertEqual(cached?.userID, "usr_alice_42")
        XCTAssertEqual(cached?.isGuest, false)
        XCTAssertTrue(store.isCredentialStoreLocked)
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_alice_42")
    }

    @MainActor
    func testLogoutOnOptionalServerRejoinsAsGuestWhenRequestedAndClearsUserIdentity() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON(authMode: "optional")) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/channels/root/token" {
                let hasBearer = request.value(forHTTPHeaderField: "Authorization") != nil
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(
                        token: hasBearer ? "jwt_auth" : "jwt_guest_again",
                        identity: hasBearer ? "usr_alice_42" : "guest-alice",
                        displayName: hasBearer ? "Alice" : "Guest Alice"
                    )
                )
            }
            if path == "/api/v1/auth/logout" {
                return (self.makeHTTPResponse(for: request), Data(#"{"revoked":true}"#.utf8))
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let session = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON())
        try store.saveAuthenticatedSession(session, forServerURL: baseURL.absoluteString)
        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-alice", displayName: "Guest Alice"),
            autoJoinRoot: true
        )
        XCTAssertEqual(store.activeJoinTokenIdentity, "usr_alice_42")

        await store.logoutAndClearCredentials(keepConnectedAsGuest: true)
        XCTAssertTrue(AccountAuthMockURLProtocol.requests().contains { $0.path == "/api/v1/auth/logout" })
        XCTAssertNil(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString))
        XCTAssertEqual(store.activeJoinTokenIdentity, "guest-alice")
        XCTAssertEqual(store.effectiveLocalIdentity, "guest-alice")
        XCTAssertFalse(store.isSignedInToServerAccount)
    }

    // MARK: - 5. DM 403 account_required privacy-safe mapping

    @MainActor
    func testDirectMessage403AccountRequiredUsesStaticCopyWithZeroLeakage() async {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let secretPeer = "usr_secret_peer_identity_99"
        let secretBody = "super private dm text body"

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                return (self.makeHTTPResponse(for: request), self.serverInfoJSON(guestDirectMessages: false))
            }
            if path == "/api/v1/channels" {
                return (self.makeHTTPResponse(for: request), self.channelsJSON())
            }
            if path == "/api/v1/presence" {
                return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8))
            }
            if path == "/api/v1/channels/root/token" {
                return (self.makeHTTPResponse(for: request), self.joinTokenJSON(token: "jwt_guest", identity: "guest-1", displayName: "Guest"))
            }
            if path == "/api/v1/direct-messages/\(secretPeer)" && request.httpMethod == "POST" {
                let err = Data("{\"error\":{\"code\":\"account_required\",\"message\":\"internal leak \(secretPeer) \(secretBody)\"}}".utf8)
                return (self.makeHTTPResponse(for: request, status: 403), err)
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: true
        )

        let ok = await store.sendDirectMessage(to: secretPeer, displayName: "Peer", body: secretBody)
        XCTAssertFalse(ok)
        XCTAssertTrue(store.directMessageRequiresAccount)
        XCTAssertEqual(store.toast?.message, "Direct messages require a signed-in account.")
        XCTAssertEqual(store.toast?.action, .openAccountAuth)
        XCTAssertEqual(store.toast?.actionLabel, "Sign In")

        let failedMessage = store.directMessages(for: secretPeer).first
        XCTAssertEqual(failedMessage?.deliveryState, .failed)
        XCTAssertEqual(failedMessage?.failureReason, "Sign in required")

        let toastText = store.toast?.message ?? ""
        XCTAssertFalse(toastText.contains(secretPeer))
        XCTAssertFalse(toastText.contains(secretBody))
        XCTAssertFalse(toastText.contains("internal leak"))
    }

    // MARK: - 6. authenticateAdmin capability gating & 404 short-circuit

    @MainActor
    func testAuthenticateAdminUnavailableMakesZeroNetworkCalls() async {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON(adminAPIAvailable: false)) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: false
        )
        let beforeCount = AccountAuthMockURLProtocol.requests().count
        let operatorSecret = "mumbo_admin_secret_token_never_leak"

        let ok = await store.authenticateAdmin(token: operatorSecret)
        XCTAssertFalse(ok)
        XCTAssertEqual(AccountAuthMockURLProtocol.requests().count, beforeCount)
        XCTAssertEqual(store.moderationError, MumboAccountAuthCopy.adminAPIUnavailableMessage)
        XCTAssertFalse(store.moderationError?.contains(operatorSecret) ?? false)
    }

    @MainActor
    func testAuthenticateAdmin404ShortCircuitsWithoutCallingMeAndWorksWhenCapabilityIsNil() async {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let operatorSecret = "mumbo_admin_404_secret_token"

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.serverInfoJSON(authMode: nil, allowLocalAccounts: nil, guestDirectMessages: nil, adminAPIAvailable: nil)
                )
            }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/admin/auth/login" {
                return (
                    self.makeHTTPResponse(for: request, status: 404),
                    Data("{\"error\":{\"code\":\"not_found\",\"message\":\"echo \(operatorSecret)\"}}".utf8)
                )
            }
            if path == "/api/v1/admin/auth/me" {
                XCTFail("Must never fall back to GET /api/v1/admin/auth/me on HTTP 404")
                return (self.makeHTTPResponse(for: request, status: 200), Data(#"{}"#.utf8))
            }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: false
        )
        XCTAssertNil(store.serverInfo?.adminAPIAvailable)

        let ok = await store.authenticateAdmin(token: operatorSecret)
        XCTAssertFalse(ok)
        let paths = AccountAuthMockURLProtocol.requests().map(\.path)
        XCTAssertTrue(paths.contains("/api/v1/admin/auth/login"))
        XCTAssertFalse(paths.contains("/api/v1/admin/auth/me"))
        XCTAssertEqual(store.moderationError, MumboAccountAuthCopy.adminAPINotFoundMessage)
        XCTAssertFalse(store.moderationError?.contains(operatorSecret) ?? false)
    }

    @MainActor
    func testAuthenticateAdminNon404FailureRedactsSubmittedToken() async {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let operatorSecret = "mumbo_admin_bad_token_echo_check"
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON(adminAPIAvailable: true)) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/admin/auth/login" || path == "/api/v1/admin/auth/me" {
                return (
                    self.makeHTTPResponse(for: request, status: 401),
                    Data("{\"error\":{\"code\":\"unauthorized\",\"message\":\"bad token \(operatorSecret)\"}}".utf8)
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: false
        )
        let ok = await store.authenticateAdmin(token: operatorSecret)
        XCTAssertFalse(ok)
        XCTAssertFalse(store.moderationError?.contains(operatorSecret) ?? false)
        XCTAssertEqual(store.moderationError, "Operator token was rejected (HTTP 401).")
    }

    // MARK: - 7. Rework regression tests: server-switch/logout races & remint failure

    @MainActor
    func testAuthenticateSessionDiscardsStaleResponseAfterServerSwitch() async throws {
        let suite = "com.mumbo.tests.account-auth.race.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let credStore = MumboInMemoryCredentialStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountAuthMockURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore,
            preferences: MumboPreferencesStore(userDefaults: defaults),
            authenticatedEventStreamFactory: { _, _, _ in AsyncThrowingStream { $0.onTermination = { _ in } } },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: urlSession) }
        )

        let alphaURL = URL(string: "https://alpha.example.test")!
        let betaURL = URL(string: "https://beta.example.test")!
        let authEntered = DispatchSemaphore(value: 0)
        let releaseAuth = DispatchSemaphore(value: 0)

        AccountAuthMockURLProtocol.install { request in
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                let serverID = host == "beta.example.test" ? "srv_beta" : "srv_alpha"
                let json = """
                {"server_id":"\(serverID)","name":"\(host)","version":"1.0.0","protocol_version":"1","livekit_url":"wss://lk.example.test","root_channel_id":"root","channel_count":1,"auth_mode":"optional","allow_local_accounts":true,"guest_direct_messages":false,"admin_api_available":true}
                """
                return (self.makeHTTPResponse(for: request), Data(json.utf8))
            }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/channels/root/token" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(token: "jwt_\(host)", identity: "guest-\(host)", displayName: "Guest")
                )
            }
            if path == "/api/v1/auth/session" && host == "alpha.example.test" {
                authEntered.signal()
                _ = releaseAuth.wait(timeout: .now() + 5)
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(userID: "usr_alpha_stale", accessToken: "mbs_alpha_stale", refreshToken: "mbr_alpha_stale")
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "Alpha", baseURLString: alphaURL.absoluteString, identity: "guest-a", displayName: "Guest A"),
            autoJoinRoot: false
        )

        let loginTask = Task { @MainActor in
            try await store.authenticateSession(
                request: AuthSessionRequest(mode: "local_login", username: "alice", password: "password123")
            )
        }
        let entered = await Task.detached { authEntered.wait(timeout: .now() + 5) == .success }.value
        XCTAssertTrue(entered)

        await store.connect(
            to: MumboServerBookmark(name: "Beta", baseURLString: betaURL.absoluteString, identity: "guest-b", displayName: "Guest B"),
            autoJoinRoot: false
        )
        releaseAuth.signal()

        do {
            _ = try await loginTask.value
            XCTFail("Expected CancellationError when server switched mid-login")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertNil(try credStore.loadAuthSession(forServerURL: alphaURL.absoluteString))
        XCTAssertNil(try credStore.loadAuthSession(forServerURL: betaURL.absoluteString))
        XCTAssertEqual(store.effectiveLocalIdentity, "guest-b")
        XCTAssertFalse(store.isSignedInToServerAccount)
        XCTAssertFalse(
            AccountAuthMockURLProtocol.requests().contains {
                $0.authorization == "Bearer mbs_alpha_stale"
            }
        )
    }

    @MainActor
    func testValidateAuthenticatedSessionDiscardsStale200And401AfterLogout() async throws {
        for statusCode in [200, 401] {
            let credStore = MumboInMemoryCredentialStore()
            let (store, suite) = makeStore(credentialStore: credStore)
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            let meEntered = DispatchSemaphore(value: 0)
            let releaseMe = DispatchSemaphore(value: 0)

            AccountAuthMockURLProtocol.install { request in
                let path = request.url?.path ?? ""
                if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
                if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
                if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
                if path == "/api/v1/auth/logout" { return (self.makeHTTPResponse(for: request), Data(#"{"revoked":true}"#.utf8)) }
                if path == "/api/v1/auth/me" {
                    meEntered.signal()
                    _ = releaseMe.wait(timeout: .now() + 5)
                    if statusCode == 401 {
                        return (self.makeHTTPResponse(for: request, status: 401), Data(#"{"error":{"code":"unauthorized","message":"expired"}}"#.utf8))
                    }
                    return (
                        self.makeHTTPResponse(for: request),
                        Data(#"{"user":{"user_id":"usr_alice_42","display_name":"Alice Zombie","username":"alice","provider":"local","created_at":"2026-12-28T00:00:00Z","updated_at":"2026-12-28T00:10:00Z","last_seen_at":"2026-12-28T00:10:00Z"},"family_id":"fam_test_1","access_expires_at":"2026-12-28T02:00:00Z","auth_method":"local_login"}"#.utf8)
                    )
                }
                if path == "/api/v1/auth/refresh" {
                    XCTFail("Stale 401 from /auth/me after logout must never trigger /auth/refresh")
                    return (self.makeHTTPResponse(for: request), self.authSessionJSON())
                }
                return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
            }

            let session = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON())
            try store.saveAuthenticatedSession(session, forServerURL: baseURL.absoluteString)
            await store.connect(
                to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
                autoJoinRoot: false
            )

            let validateTask = Task { @MainActor in
                await store.validateAuthenticatedSession()
            }
            let entered = await Task.detached { meEntered.wait(timeout: .now() + 5) == .success }.value
            XCTAssertTrue(entered)

            await store.logoutAndClearCredentials()
            releaseMe.signal()

            let outcome = await validateTask.value
            guard case .none = outcome else {
                return XCTFail("Expected .none after logout invalidated in-flight /auth/me (status \(statusCode))")
            }
            XCTAssertNil(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString))
            XCTAssertNil(store.resolvedIdentity)
            XCTAssertFalse(
                AccountAuthMockURLProtocol.requests().contains { $0.path == "/api/v1/auth/refresh" }
            )
        }
    }

    @MainActor
    func testAuthenticateSessionRemintFailureClearsStaleGuestTokenAndSkipsDMReload() async throws {
        let sseCapture = SSECapture()
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore, sseCapture: sseCapture)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON(guestDirectMessages: false)) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/channels/root/token" {
                if request.value(forHTTPHeaderField: "Authorization") != nil {
                    return (
                        self.makeHTTPResponse(for: request, status: 403),
                        Data(#"{"error":{"code":"channel_password_required","message":"password required"}}"#.utf8)
                    )
                }
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(token: "jwt_guest_alice", identity: "guest-alice", displayName: "Guest Alice")
                )
            }
            if path == "/api/v1/auth/session" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(userID: "usr_alice_42", displayName: "Alice Account", accessToken: "mbs_auth_pw", refreshToken: "mbr_auth_pw")
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "T", baseURLString: baseURL.absoluteString, identity: "guest-alice", displayName: "Guest Alice"),
            autoJoinRoot: true
        )
        XCTAssertEqual(store.activeJoinTokenIdentity, "guest-alice")
        store.setFocusedDirectPeer("usr_bob")
        try await Task.sleep(for: .milliseconds(25))
        let guestSSETokensBefore = await sseCapture.snapshot()
        let guestSSECountBefore = guestSSETokensBefore.filter { $0 == "jwt_guest_alice" }.count
        let dmCallsBefore = AccountAuthMockURLProtocol.requests().filter {
            $0.path.hasPrefix("/api/v1/direct-messages") && $0.authorization == "Bearer jwt_guest_alice"
        }.count

        let summary = try await store.authenticateSession(
            request: AuthSessionRequest(mode: "local_login", username: "alice", password: "password123")
        )
        XCTAssertEqual(summary.userID, "usr_alice_42")
        XCTAssertNil(store.activeChannelID)
        XCTAssertNil(store.activeJoinTokenIdentity)
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_alice_42")
        XCTAssertTrue(store.isSignedInToServerAccount)

        try await Task.sleep(for: .milliseconds(25))
        let guestSSETokensAfter = await sseCapture.snapshot()
        XCTAssertEqual(
            guestSSETokensAfter.filter { $0 == "jwt_guest_alice" }.count,
            guestSSECountBefore,
            "Must never restart SSE with stale guest join token after failed re-mint"
        )
        let dmCallsAfter = AccountAuthMockURLProtocol.requests().filter {
            $0.path.hasPrefix("/api/v1/direct-messages") && $0.authorization == "Bearer jwt_guest_alice"
        }.count
        XCTAssertEqual(dmCallsAfter, dmCallsBefore, "Must never call DM APIs with stale guest join token after failed re-mint")
    }

    @MainActor
    func testConnectRestoresSessionBeforeSpeculativeJoinAndRefreshesWithin60Seconds() async throws {
        let orderLock = NSLock()
        var requestOrder: [String] = []
        var tokenDisplayNames: [String] = []
        var tokenAuthHeaders: [String?] = []

        func record(_ path: String, auth: String?, body: Data?) {
            orderLock.lock()
            defer { orderLock.unlock() }
            requestOrder.append(path)
            if path == "/api/v1/channels/root/token" {
                tokenAuthHeaders.append(auth)
                if let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let name = obj["display_name"] as? String {
                    tokenDisplayNames.append(name)
                }
            }
        }

        // Exactly 60 seconds left until 2026-12-28T01:00:00Z -> must proactively refresh before minting join token.
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(
            credentialStore: credStore,
            nowProvider: { ISO8601DateFormatter().date(from: "2026-12-28T00:59:00Z")! }
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let body = request.httpBody ?? Self.readStreamBody(request)
            record(path, auth: request.value(forHTTPHeaderField: "Authorization"), body: body)
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/auth/refresh" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(
                        userID: "usr_alice_42",
                        displayName: "",
                        username: "alice",
                        accessToken: "mbs_rotated_60s",
                        refreshToken: "mbr_rotated_60s"
                    )
                )
            }
            if path == "/api/v1/channels/root/token" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.joinTokenJSON(token: "jwt_alice_rotated", identity: "usr_alice_42", displayName: "alice")
                )
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let initial = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(userID: "usr_alice_42", displayName: "", username: "alice", accessToken: "mbs_old", refreshToken: "mbr_old")
        )
        try store.saveAuthenticatedSession(initial, forServerURL: baseURL.absoluteString)

        await store.connect(
            to: MumboServerBookmark(
                name: "Test",
                baseURLString: baseURL.absoluteString,
                identity: "guest-placeholder",
                displayName: "Guest Placeholder"
            ),
            autoJoinRoot: true
        )

        let refreshIdx = try XCTUnwrap(requestOrder.firstIndex(of: "/api/v1/auth/refresh"))
        let tokenIdx = try XCTUnwrap(requestOrder.firstIndex(of: "/api/v1/channels/root/token"))
        XCTAssertLessThan(refreshIdx, tokenIdx, "Proactive refresh must run before speculative/join token request")
        XCTAssertEqual(tokenAuthHeaders, ["Bearer mbs_rotated_60s"], "Must join once with rotated bearer token and zero Guest flash")
        XCTAssertEqual(tokenDisplayNames, ["alice"], "Must send username instead of raw usr_ ID when display_name is blank")
        XCTAssertEqual(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString)?.refreshToken, "mbr_rotated_60s")
        XCTAssertEqual(store.effectiveLocalDisplayName, "alice")

        // At 61 seconds remaining, proactive refresh must NOT fire.
        let credStoreFresh = MumboInMemoryCredentialStore()
        let (freshStore, freshSuite) = makeStore(
            credentialStore: credStoreFresh,
            nowProvider: { ISO8601DateFormatter().date(from: "2026-12-28T00:58:59Z")! }
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: freshSuite) }
        AccountAuthMockURLProtocol.reset()
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/auth/refresh" {
                XCTFail("Must not refresh when > 60s remain on access token")
            }
            if path == "/api/v1/channels/root/token" {
                return (self.makeHTTPResponse(for: request), self.joinTokenJSON(token: "jwt_fresh", identity: "usr_alice_42", displayName: "alice"))
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }
        try freshStore.saveAuthenticatedSession(initial, forServerURL: baseURL.absoluteString)
        await freshStore.connect(
            to: MumboServerBookmark(name: "Test", baseURLString: baseURL.absoluteString, identity: "guest-1", displayName: "Guest"),
            autoJoinRoot: true
        )
        XCTAssertFalse(AccountAuthMockURLProtocol.requests().contains { $0.path == "/api/v1/auth/refresh" })
    }

    @MainActor
    func testConnectReauthenticatesWithRememberedPasswordWhenRefreshExpiredOrRevoked() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(
            credentialStore: credStore,
            nowProvider: { ISO8601DateFormatter().date(from: "2026-12-28T02:00:00Z")! }
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var reauthShouldFail = false
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/auth/refresh" {
                return (
                    self.makeHTTPResponse(for: request, status: 401),
                    Data(#"{"error":{"code":"refresh_expired","message":"revoked"}}"#.utf8)
                )
            }
            if path == "/api/v1/auth/session" {
                if reauthShouldFail {
                    return (
                        self.makeHTTPResponse(for: request, status: 401),
                        Data(#"{"error":{"code":"invalid_credentials","message":"bad password"}}"#.utf8)
                    )
                }
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(
                        userID: "usr_alice_42",
                        displayName: "Alice Reauthed",
                        username: "alice",
                        accessToken: "mbs_reauthed",
                        refreshToken: "mbr_reauthed"
                    )
                )
            }
            if path == "/api/v1/channels/root/token" {
                return (self.makeHTTPResponse(for: request), self.joinTokenJSON(token: "jwt_reauthed", identity: "usr_alice_42", displayName: "Alice Reauthed"))
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: "alice",
            displayName: "Alice",
            authMode: .account,
            savedUsername: "alice",
            rememberPassword: true
        )
        store.addBookmark(bookmark)
        let expired = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON(accessToken: "mbs_dead", refreshToken: "mbr_dead"))
        try store.saveAuthenticatedSession(expired, forServerURL: baseURL.absoluteString)
        try store.saveAccountPassword("correct_pw", forServerURL: baseURL.absoluteString, username: "alice")

        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertTrue(store.isSignedInToServerAccount)
        XCTAssertEqual(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString)?.accessToken, "mbs_reauthed")
        let tokenReqs = AccountAuthMockURLProtocol.requests().filter { $0.path == "/api/v1/channels/root/token" }
        XCTAssertEqual(tokenReqs.count, 1)
        XCTAssertEqual(tokenReqs.first?.authorization, "Bearer mbs_reauthed")

        // When re-auth fails, must surface error toast and NEVER silently downgrade to Guest.
        await store.disconnectFromServer()
        reauthShouldFail = true
        let expiredAgain = try JSONDecoder().decode(AuthSessionResponse.self, from: authSessionJSON(accessToken: "mbs_dead2", refreshToken: "mbr_dead2"))
        try store.saveAuthenticatedSession(expiredAgain, forServerURL: baseURL.absoluteString)
        AccountAuthMockURLProtocol.reset()
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/auth/refresh" {
                return (self.makeHTTPResponse(for: request, status: 401), Data(#"{"error":{"code":"refresh_revoked","message":"revoked"}}"#.utf8))
            }
            if path == "/api/v1/auth/session" {
                return (self.makeHTTPResponse(for: request, status: 401), Data(#"{"error":{"code":"invalid_credentials","message":"bad password"}}"#.utf8))
            }
            if path == "/api/v1/channels/root/token" {
                XCTFail("Must never mint Guest join token when remembered-password re-auth fails")
            }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertEqual(store.toast?.type, .error)
    }

    @MainActor
    func testPreConnectAccountLoginAuthenticatesBeforeJoinWithZeroDoubleJoin() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var order: [String] = []
        let orderLock = NSLock()
        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            orderLock.lock()
            order.append(path)
            orderLock.unlock()
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            if path == "/api/v1/auth/session" {
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(
                        userID: "usr_bob_7",
                        displayName: "usr_bob_7",
                        username: "bob",
                        accessToken: "mbs_bob_first",
                        refreshToken: "mbr_bob_first"
                    )
                )
            }
            if path == "/api/v1/channels/root/token" {
                return (self.makeHTTPResponse(for: request), self.joinTokenJSON(token: "jwt_bob", identity: "usr_bob_7", displayName: "bob"))
            }
            return (self.makeHTTPResponse(for: request), Data(#"{"read_cursors":[]}"#.utf8))
        }

        let bookmark = MumboServerBookmark(
            name: "PreConnect",
            baseURLString: baseURL.absoluteString,
            identity: "bob",
            displayName: "",
            authMode: .account,
            savedUsername: "bob",
            rememberPassword: true
        )
        await store.connect(to: bookmark, autoJoinRoot: true, accountPassword: "bob_password_123", rememberPassword: true)

        let authIdx = try XCTUnwrap(order.firstIndex(of: "/api/v1/auth/session"))
        let tokenIdx = try XCTUnwrap(order.firstIndex(of: "/api/v1/channels/root/token"))
        XCTAssertLessThan(authIdx, tokenIdx)
        let tokenReqs = AccountAuthMockURLProtocol.requests().filter { $0.path == "/api/v1/channels/root/token" }
        XCTAssertEqual(tokenReqs.count, 1)
        XCTAssertEqual(tokenReqs.first?.authorization, "Bearer mbs_bob_first")
        XCTAssertEqual(try credStore.loadAccountPassword(forServerURL: baseURL.absoluteString), "bob_password_123")
        XCTAssertEqual(store.effectiveLocalDisplayName, "bob")

        let conv = MumboDirectConversation(
            peerIdentity: "usr_bob_7",
            peerDisplayName: "usr_bob_7",
            lastMessageID: "m1",
            lastMessageSeq: 1,
            lastMessagePreview: "hi",
            lastMessageSenderIdentity: "usr_bob_7",
            lastMessageAt: "2026-12-28T00:00:00Z"
        )
        XCTAssertEqual(conv.resolvedDisplayName, "Member")
    }

    @MainActor
    func testCrossAccountPasswordOwnerMismatchFailsClosed() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // (a) Quick Connect remembered password for "alice" with NO saved bookmark must NOT be offered to "bob".
        try store.saveAccountPassword("alice_only_pw", forServerURL: baseURL.absoluteString, username: "alice")
        XCTAssertTrue(store.hasStoredAuthOrPassword(forServerURL: baseURL.absoluteString, expectedUsername: "alice"))
        XCTAssertFalse(store.hasStoredAuthOrPassword(forServerURL: baseURL.absoluteString, expectedUsername: "bob"))

        AccountAuthMockURLProtocol.install { request in
            XCTFail("Must never send Alice's password or join token when connecting as Bob (\(request.url?.path ?? ""))")
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        let bobBookmark = MumboServerBookmark(
            name: "Bob",
            baseURLString: baseURL.absoluteString,
            identity: "bob",
            displayName: "Bob",
            authMode: .account,
            savedUsername: "bob",
            rememberPassword: true
        )
        await store.connect(to: bobBookmark, autoJoinRoot: true)
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertEqual(store.toast?.type, .error)

        // (b) Stored non-guest session with missing/nil username must NOT match Account bookmark "bob" or trigger single-slot reauth.
        let nameless = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(userID: "usr_unknown", displayName: "Unknown", username: nil, accessToken: "mbs_u", refreshToken: "mbr_u")
        )
        try store.saveAuthenticatedSession(nameless, forServerURL: baseURL.absoluteString)
        XCTAssertFalse(store.hasStoredAuthOrPassword(forServerURL: baseURL.absoluteString, expectedUsername: "bob"))
        await store.connect(to: bobBookmark, autoJoinRoot: true)
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertEqual(store.toast?.type, .error)
    }

    @MainActor
    func testMissingPasswordOwnerMetadataFailsClosedEvenWithSingleOptedInBookmark() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(credentialStore: credStore)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // Orphaned password stored directly in Keychain with NO owner metadata in UserDefaults.
        try credStore.saveAccountPassword("ownerless_pw", forServerURL: baseURL.absoluteString)
        let bobBookmark = MumboServerBookmark(
            name: "Bob Only",
            baseURLString: baseURL.absoluteString,
            identity: "bob",
            displayName: "Bob",
            authMode: .account,
            savedUsername: "bob",
            rememberPassword: true
        )
        store.addBookmark(bobBookmark)
        store.hydrateSavedIdentities()

        XCTAssertTrue(store.hasRememberedPassword(forServerURL: baseURL.absoluteString))
        XCTAssertFalse(store.hasStoredAuthOrPassword(forServerURL: baseURL.absoluteString, expectedUsername: "bob"))

        AccountAuthMockURLProtocol.install { request in
            XCTFail("Must never send ownerless Keychain password for Bob (\(request.url?.path ?? ""))")
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }
        await store.connect(to: bobBookmark, autoJoinRoot: true)
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.toast?.type, .error)
    }

    @MainActor
    func testConnectStaleTaskAfterLogoutOrDisconnectDoesNotWriteBack() async throws {
        for cancelWithLogout in [true, false] {
            let credStore = MumboInMemoryCredentialStore()
            let (store, suite) = makeStore(credentialStore: credStore)
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            let authEntered = DispatchSemaphore(value: 0)
            let releaseAuth = DispatchSemaphore(value: 0)
            AccountAuthMockURLProtocol.reset()
            AccountAuthMockURLProtocol.install { request in
                let path = request.url?.path ?? ""
                if path == "/api/v1/auth/session" {
                    authEntered.signal()
                    _ = releaseAuth.wait(timeout: .now() + 5)
                    return (
                        self.makeHTTPResponse(for: request),
                        self.authSessionJSON(
                            userID: "usr_stale",
                            displayName: "Stale User",
                            username: "stale",
                            accessToken: "mbs_stale",
                            refreshToken: "mbr_stale"
                        )
                    )
                }
                if path == "/api/v1/auth/logout" {
                    return (self.makeHTTPResponse(for: request), Data(#"{"revoked":true}"#.utf8))
                }
                return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
            }

            let bookmark = MumboServerBookmark(
                name: "Race",
                baseURLString: baseURL.absoluteString,
                identity: "stale",
                displayName: "Stale",
                authMode: .account,
                savedUsername: "stale",
                rememberPassword: true
            )
            let connectTask = Task { @MainActor in
                await store.connect(to: bookmark, autoJoinRoot: true, accountPassword: "stale_pw", rememberPassword: true)
            }
            let entered = await Task.detached { authEntered.wait(timeout: .now() + 5) == .success }.value
            XCTAssertTrue(entered)

            if cancelWithLogout {
                await store.logoutAndClearCredentials()
            } else {
                await store.disconnectFromServer()
            }
            releaseAuth.signal()
            await connectTask.value

            XCTAssertNil(try credStore.loadAuthSession(forServerURL: baseURL.absoluteString))
            XCTAssertNil(try credStore.loadAccountPassword(forServerURL: baseURL.absoluteString))
            XCTAssertFalse(store.isConnectedToServer)
            XCTAssertFalse(store.isLoading)
            XCTAssertNil(store.resolvedIdentity)
        }
    }

    @MainActor
    func testConnectToServerBHandshakeFailureRestoresServerAAuthContext() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let serverA = URL(string: "https://alpha.example.test")!
        let serverB = URL(string: "https://beta.example.test")!
        let suite = "com.mumbo.tests.rollback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountAuthMockURLProtocol.self]
        let urlSession = URLSession(configuration: config)

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: credStore,
            preferences: MumboPreferencesStore(userDefaults: defaults),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: urlSession) },
            nowProvider: { ISO8601DateFormatter().date(from: "2026-12-28T00:30:00Z")! }
        )

        AccountAuthMockURLProtocol.install { request in
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            if host == "beta.example.test" {
                return (
                    self.makeHTTPResponse(for: request, status: 500),
                    Data(#"{"error":{"code":"internal_error","message":"boom"}}"#.utf8)
                )
            }
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        let alice = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(userID: "usr_alice_42", displayName: "Alice", username: "alice", accessToken: "mbs_a", refreshToken: "mbr_a")
        )
        let bob = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(userID: "usr_bob_99", displayName: "Bob", username: "bob", accessToken: "mbs_b", refreshToken: "mbr_b")
        )
        try store.saveAuthenticatedSession(bob, forServerURL: serverB.absoluteString)
        try store.saveAuthenticatedSession(alice, forServerURL: serverA.absoluteString)

        await store.connect(
            to: MumboServerBookmark(name: "A", baseURLString: serverA.absoluteString, identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_alice_42")

        await store.connect(
            to: MumboServerBookmark(name: "B", baseURLString: serverB.absoluteString, identity: "bob", displayName: "Bob"),
            autoJoinRoot: false
        )
        XCTAssertEqual(store.activeBookmark?.baseURLString, serverA.absoluteString)
        XCTAssertEqual(store.resolvedIdentity?.userID, "usr_alice_42")
        XCTAssertEqual(store.effectiveLocalIdentity, "usr_alice_42")
    }

    @MainActor
    func testConnectProactiveRefreshTransientLockPausesReconnect() async throws {
        let credStore = MumboInMemoryCredentialStore()
        let (store, suite) = makeStore(
            credentialStore: credStore,
            nowProvider: { ISO8601DateFormatter().date(from: "2026-12-28T00:59:30Z")! }
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let initial = try JSONDecoder().decode(
            AuthSessionResponse.self,
            from: authSessionJSON(userID: "usr_alice_42", displayName: "Alice", username: "alice", accessToken: "mbs_old", refreshToken: "mbr_old")
        )
        try store.saveAuthenticatedSession(initial, forServerURL: baseURL.absoluteString)

        AccountAuthMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/auth/refresh" {
                credStore.simulatedWriteError = .interactionNotAllowed
                return (
                    self.makeHTTPResponse(for: request),
                    self.authSessionJSON(userID: "usr_alice_42", displayName: "Alice", username: "alice", accessToken: "mbs_rot", refreshToken: "mbr_rot")
                )
            }
            if path == "/api/v1/channels/root/token" {
                XCTFail("Must not mint join token when Keychain write reports transient lock")
            }
            if path == "/api/v1/server" { return (self.makeHTTPResponse(for: request), self.serverInfoJSON()) }
            if path == "/api/v1/channels" { return (self.makeHTTPResponse(for: request), self.channelsJSON()) }
            if path == "/api/v1/presence" { return (self.makeHTTPResponse(for: request), Data(#"{"participants":[]}"#.utf8)) }
            return (self.makeHTTPResponse(for: request), Data(#"{}"#.utf8))
        }

        await store.connect(
            to: MumboServerBookmark(name: "Locked", baseURLString: baseURL.absoluteString, identity: "alice", displayName: "Alice"),
            autoJoinRoot: true
        )
        XCTAssertTrue(store.isCredentialStoreLocked)
        XCTAssertFalse(AccountAuthMockURLProtocol.requests().contains { $0.path == "/api/v1/channels/root/token" })
    }

    func testServerInfoCapabilitiesAdvertiseServerAudioMixOrDefaultDirect() throws {
        let withMixJSON = """
        {"name":"Mix","version":"1.0.0","protocol_version":"1","root_channel_id":"root","channel_count":1,"capabilities":{"server_audio_mix":true,"default_downlink_audio_mode":"mixed"}}
        """
        let withMix = try JSONDecoder().decode(MumboServerInfo.self, from: Data(withMixJSON.utf8))
        XCTAssertTrue(withMix.supportsServerAudioMix)
        XCTAssertEqual(withMix.defaultDownlinkAudioMode, .mixed)

        let withoutMixJSON = """
        {"name":"Legacy","version":"0.9.0","protocol_version":"1","root_channel_id":"root","channel_count":1}
        """
        let withoutMix = try JSONDecoder().decode(MumboServerInfo.self, from: Data(withoutMixJSON.utf8))
        XCTAssertFalse(withoutMix.supportsServerAudioMix)
        XCTAssertEqual(withoutMix.defaultDownlinkAudioMode, .direct)
    }

    private static func readStreamBody(_ request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }
}
