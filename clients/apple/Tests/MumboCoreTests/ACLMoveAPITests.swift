import Foundation
import XCTest
@testable import MumboCore

private final class ACLMoveMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let query: String?
        let authorization: String?
        let identityHeader: String?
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

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let record = RecordedRequest(
            method: request.httpMethod ?? "",
            path: request.url?.path ?? "",
            query: request.url?.query,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            identityHeader: request.value(forHTTPHeaderField: "X-Mumbo-Identity"),
            body: Self.readBody(from: request)
        )
        Self.lock.lock()
        Self.recorded.append(record)
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ACLMoveAPITests: XCTestCase {
    private let baseURL = URL(string: "https://mumbo.example.test")!

    private func makeMockClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ACLMoveMockURLProtocol.self]
        let session = URLSession(configuration: config)
        return MumboAPIClient(baseURL: baseURL, session: session)
    }

    private func jsonResponse(
        for request: URLRequest,
        status: Int = 200,
        json: String
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url ?? baseURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(json.utf8))
    }

    override func tearDown() {
        ACLMoveMockURLProtocol.reset()
        super.tearDown()
    }

    func testEffectivePermissionsDecodingWithAndWithoutMove() throws {
        let decoder = JSONDecoder()

        let omittedJSON = """
        {
          "traverse": true,
          "enter": true,
          "speak": true,
          "text_message": true,
          "screen_share": false,
          "screen_share_audio": false,
          "camera": false,
          "write_acl": false
        }
        """
        let omitted = try decoder.decode(EffectivePermissions.self, from: Data(omittedJSON.utf8))
        XCTAssertFalse(omitted.move)

        let enabledJSON = """
        {
          "traverse": true,
          "enter": true,
          "speak": true,
          "text_message": true,
          "screen_share": false,
          "screen_share_audio": false,
          "camera": false,
          "write_acl": false,
          "move": true
        }
        """
        let enabled = try decoder.decode(EffectivePermissions.self, from: Data(enabledJSON.utf8))
        XCTAssertTrue(enabled.move)
        XCTAssertEqual(ACLPermission.move.rawValue, "move")
        XCTAssertEqual(ACLPermission.move.displayName, "Move Participants")
        XCTAssertEqual(ACLPermission.move.sfSymbol, "arrow.right.arrow.left")
    }

    func testMoveChannelParticipantRequestEncodingHasNoUnknownFields() throws {
        let encoder = JSONEncoder()

        let minimal = MoveChannelParticipantRequest(targetChannelID: "ops", reason: "  ", password: "")
        let minimalObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(minimal)) as? [String: Any]
        )
        XCTAssertEqual(Set(minimalObj.keys), Set(["target_channel_id"]))
        XCTAssertEqual(minimalObj["target_channel_id"] as? String, "ops")

        let full = MoveChannelParticipantRequest(
            targetChannelID: "stage",
            reason: "Ready for briefing",
            password: "  exact-pass  "
        )
        let fullObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(full)) as? [String: Any]
        )
        XCTAssertEqual(Set(fullObj.keys), Set(["target_channel_id", "reason", "password"]))
        XCTAssertEqual(fullObj["target_channel_id"] as? String, "stage")
        XCTAssertEqual(fullObj["reason"] as? String, "Ready for briefing")
        XCTAssertEqual(fullObj["password"] as? String, "  exact-pass  ")
    }

    func testMoveChannelParticipantUsesHeaderOnlyAuthAndDecodesBothMoveModes() async throws {
        let client = makeMockClient()
        let syntheticJWT = "jwt.synthetic.move-token"

        ACLMoveMockURLProtocol.install { [self] request in
            if request.url?.path.contains("bob") == true {
                return jsonResponse(
                    for: request,
                    json: #"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move","request_id":"req-sfu-1"}"#
                )
            }
            return jsonResponse(
                for: request,
                json: #"{"room_name":"mumbo-root","identity":"carol","action":"move","reason":"handoff","ok":true,"target_channel_id":"studio","destination_room":"mumbo-studio","move_mode":"rpc_switch","request_id":"req-rpc-2"}"#
            )
        }

        let sfuRes = try await client.moveChannelParticipant(
            sourceChannelID: "root",
            identity: "bob",
            targetChannelID: "ops",
            bearerToken: syntheticJWT
        )
        XCTAssertTrue(sfuRes.ok)
        XCTAssertEqual(sfuRes.action, .move)
        XCTAssertEqual(sfuRes.moveMode, "sfu_move")
        XCTAssertEqual(sfuRes.requestID, "req-sfu-1")

        let rpcRes = try await client.moveChannelParticipant(
            sourceChannelID: "root",
            identity: "carol",
            targetChannelID: "studio",
            reason: "handoff",
            password: "secret-channel-pw",
            bearerToken: syntheticJWT
        )
        XCTAssertEqual(rpcRes.moveMode, "rpc_switch")
        XCTAssertEqual(rpcRes.requestID, "req-rpc-2")

        let recorded = ACLMoveMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 2)
        for req in recorded {
            XCTAssertEqual(req.method, "POST")
            XCTAssertNil(req.query)
            XCTAssertEqual(req.authorization, "Bearer \(syntheticJWT)")
            XCTAssertNil(req.identityHeader)
            let bodyObj = try XCTUnwrap(req.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            XCTAssertNil(bodyObj["identity"])
        }
        XCTAssertEqual(recorded[0].path, "/api/v1/channels/root/participants/bob/move")
        XCTAssertEqual(recorded[1].path, "/api/v1/channels/root/participants/carol/move")
    }

    @MainActor
    func testMoveChannelParticipantErrorCodesMapToClearMessages() async {
        let cases: [(Int, String, String)] = [
            (403, "move_permission_denied", "Move permission"),
            (403, "channel_password_required", "password"),
            (403, "invalid_channel_password", "Incorrect"),
            (404, "channel_not_found", "not found"),
            (404, "participant_not_found", "no longer"),
            (409, "channel_full", "full"),
            (409, "rpc_switch_rejected", "rejected"),
            (504, "rpc_timeout", "timed out")
        ]

        let client = makeMockClient()
        for (status, code, expectedSubstring) in cases {
            ACLMoveMockURLProtocol.install { [self] request in
                jsonResponse(
                    for: request,
                    status: status,
                    json: #"{"error":{"code":"\#(code)","message":"Server message for \#(code)"}}"#
                )
            }
            do {
                _ = try await client.moveChannelParticipant(
                    sourceChannelID: "root",
                    identity: "bob",
                    targetChannelID: "ops",
                    bearerToken: "jwt.synthetic.test"
                )
                XCTFail("Expected error for \(status) \(code)")
            } catch {
                let described = MumboSessionStore.describeMoveError(error)
                XCTAssertTrue(
                    described.localizedCaseInsensitiveContains(expectedSubstring),
                    "Expected '\(described)' to contain '\(expectedSubstring)' for \(status) \(code)"
                )
            }
        }
    }

    @MainActor
    func testStoreCanMoveGatingAndPasswordPromptAndSelfMove() async throws {
        let suiteName = "ACLMoveAPITests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = makeMockClient()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        var joinCalledForTarget: String?
        let syntheticSecret = "never-leak-this-pw-999"
        let syntheticToken = "jwt.synthetic.session-token"

        ACLMoveMockURLProtocol.install { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(
                    for: request,
                    json: #"{"name":"SynthServer","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":3}"#
                )
            case ("GET", "/api/v1/channels"):
                return jsonResponse(
                    for: request,
                    json: """
                    {"channels":[
                      {"id":"root","name":"Lobby","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}},
                      {"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","description":"","position":1,"max_users":0,"has_password":true,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}},
                      {"id":"locked","parent_id":"root","name":"Locked","room_name":"mumbo-locked","description":"","position":2,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false}}
                    ]}
                    """
                )
            case ("GET", "/api/v1/presence"):
                return jsonResponse(
                    for: request,
                    json: #"{"participants":[{"identity":"alice","display_name":"Alice","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-25T00:00:00Z"},{"identity":"bob","display_name":"Bob","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-25T00:00:00Z"}]}"#
                )
            case ("POST", "/api/v1/channels/root/participants/bob/move"):
                return jsonResponse(
                    for: request,
                    status: 403,
                    json: #"{"error":{"code":"invalid_channel_password","message":"bad password"}}"#
                )
            case ("POST", "/api/v1/channels/locked/token"):
                joinCalledForTarget = "locked"
                return jsonResponse(
                    for: request,
                    json: #"{"token":"jwt.synthetic.new-room","url":"ws://localhost:7880","room_name":"mumbo-locked","channel_id":"locked","identity":"alice","display_name":"Alice","expires_at":"2026-12-26T00:00:00Z"}"#
                )
            default:
                return jsonResponse(
                    for: request,
                    status: 404,
                    json: #"{"error":{"code":"not_found","message":"not found"}}"#
                )
            }
        }

        let bookmark = MumboServerBookmark(
            name: "SynthServer",
            baseURLString: baseURL.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.setActiveJoinToken(syntheticToken)

        let alice = MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", isSelf: true)
        let bob = MumboParticipant(id: "bob", displayName: "Bob", channelID: "root", isSelf: false)
        let ops = try XCTUnwrap(store.channels.first(where: { $0.id == "ops" }))
        let locked = try XCTUnwrap(store.channels.first(where: { $0.id == "locked" }))

        // Same-channel rejected; self allowed across channels even when move=false; other requires move on BOTH channels.
        XCTAssertFalse(store.canMoveParticipant(alice, sourceChannelID: "root", targetChannelID: "root"))
        XCTAssertTrue(store.canMoveParticipant(alice, sourceChannelID: "root", targetChannelID: "locked"))
        XCTAssertTrue(store.canMoveParticipant(bob, sourceChannelID: "root", targetChannelID: "ops"))
        XCTAssertFalse(store.canMoveParticipant(bob, sourceChannelID: "root", targetChannelID: "locked"))

        // Moving other into password-protected channel triggers retry prompt without leaking password or dropping session.
        let movedBob = await store.moveParticipant(bob, to: ops, password: syntheticSecret)
        XCTAssertFalse(movedBob)
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertEqual(store.pendingMovePasswordPrompt?.targetChannel.id, "ops")
        XCTAssertEqual(store.pendingMovePasswordPrompt?.isRetry, true)
        XCTAssertFalse((store.moderationError ?? "").contains(syntheticSecret))
        XCTAssertFalse((store.moderationError ?? "").contains(syntheticToken))
        XCTAssertFalse((store.toast?.message ?? "").contains(syntheticSecret))

        // Moving self delegates to joinChannel rather than the ACL move endpoint.
        let movedSelf = await store.moveParticipant(alice, to: locked)
        XCTAssertTrue(movedSelf)
        XCTAssertEqual(joinCalledForTarget, "locked")
        XCTAssertEqual(store.activeChannelID, "locked")

        // Verify sidebar search notification constant matches contract.
        XCTAssertEqual(
            Notification.Name.mumboFocusSidebarSearch.rawValue,
            "com.mumbo.apple.focusSidebarSearch"
        )
    }

    @MainActor
    func testMoveParticipantDiscardsStaleResponseAfterSessionScopeChange() async throws {
        let suiteName = "ACLMoveAPITests.Stale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = makeMockClient()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        let moveStarted = expectation(description: "move request started")
        let allowMoveFinish = DispatchSemaphore(value: 0)

        ACLMoveMockURLProtocol.install { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(
                    for: request,
                    json: #"{"name":"ServerA","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
                )
            case ("GET", "/api/v1/channels"):
                return jsonResponse(
                    for: request,
                    json: #"{"channels":[{"id":"root","name":"Lobby","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}},{"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","description":"","position":1,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}}]}"#
                )
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[]}"#)
            case ("POST", "/api/v1/channels/root/participants/bob/move"):
                moveStarted.fulfill()
                _ = allowMoveFinish.wait(timeout: .now() + 2.0)
                return jsonResponse(
                    for: request,
                    status: 409,
                    json: #"{"error":{"code":"channel_full","message":"full"}}"#
                )
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"missing"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "ServerA",
            baseURLString: baseURL.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.setActiveJoinToken("jwt.synthetic.scope-a")

        let bob = MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        let ops = try XCTUnwrap(store.channels.first(where: { $0.id == "ops" }))

        let moveTask = Task {
            await store.moveParticipant(bob, to: ops)
        }
        await fulfillment(of: [moveStarted], timeout: 2.0)

        // Simulate token rotation / cross-server switch before move completes.
        store.setActiveJoinToken("jwt.synthetic.scope-b")
        allowMoveFinish.signal()

        let result = await moveTask.value
        XCTAssertFalse(result)
        XCTAssertNil(store.moderationError)
        XCTAssertNil(store.pendingMovePasswordPrompt)
    }

    @MainActor
    func testModeratorMoveWithoutJoinTokenRoutesToAdminEndpoint() async throws {
        let suiteName = "ACLMoveAPITests.ModNoToken.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = makeMockClient()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        var adminMoveCalled = false
        var aclMoveCalled = false

        ACLMoveMockURLProtocol.install { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(
                    for: request,
                    json: #"{"name":"ModServer","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
                )
            case ("GET", "/api/v1/channels"):
                return jsonResponse(
                    for: request,
                    json: #"{"channels":[{"id":"root","name":"Lobby","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false}},{"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","description":"","position":1,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false}}]}"#
                )
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[]}"#)
            case ("POST", "/api/v1/admin/auth/login"):
                return jsonResponse(
                    for: request,
                    json: #"{"subject":"mod","role":"moderator","auth_method":"cookie","csrf_token":"csrf-synth","expires_at":"2026-12-26T00:00:00Z"}"#
                )
            case ("POST", "/api/v1/channels/root/participants/bob/move"):
                aclMoveCalled = true
                return jsonResponse(
                    for: request,
                    status: 403,
                    json: #"{"error":{"code":"move_permission_denied","message":"denied"}}"#
                )
            case ("POST", "/api/v1/admin/rooms/mumbo-root/participants/bob/move"):
                adminMoveCalled = true
                return jsonResponse(
                    for: request,
                    json: #"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"#
                )
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"missing"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "ModServer",
            baseURLString: baseURL.absoluteString,
            identity: "mod",
            displayName: "Mod"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        let loggedIn = await store.authenticateAdmin(token: "synth-admin-token")
        XCTAssertTrue(loggedIn)
        XCTAssertTrue(store.canModerateParticipants)

        let bob = MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        let ops = try XCTUnwrap(store.channels.first(where: { $0.id == "ops" }))

        let moved = await store.moveParticipant(bob, to: ops)
        XCTAssertTrue(moved)
        XCTAssertFalse(aclMoveCalled)
        XCTAssertTrue(adminMoveCalled)
        XCTAssertNil(store.moderationError)
    }

    @MainActor
    func testModeratorMovePermissionDeniedFallsBackToAdminEndpoint() async throws {
        let suiteName = "ACLMoveAPITests.ModFallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = makeMockClient()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        var aclMoveCalled = false
        var adminMoveCalled = false

        ACLMoveMockURLProtocol.install { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(
                    for: request,
                    json: #"{"name":"ModServer","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
                )
            case ("GET", "/api/v1/channels"):
                return jsonResponse(
                    for: request,
                    json: #"{"channels":[{"id":"root","name":"Lobby","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false}},{"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","description":"","position":1,"max_users":0,"created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false}}]}"#
                )
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[]}"#)
            case ("POST", "/api/v1/admin/auth/login"):
                return jsonResponse(
                    for: request,
                    json: #"{"subject":"mod","role":"moderator","auth_method":"cookie","csrf_token":"csrf-synth","expires_at":"2026-12-26T00:00:00Z"}"#
                )
            case ("POST", "/api/v1/channels/root/participants/bob/move"):
                aclMoveCalled = true
                return jsonResponse(
                    for: request,
                    status: 403,
                    json: #"{"error":{"code":"move_permission_denied","message":"denied"}}"#
                )
            case ("POST", "/api/v1/admin/rooms/mumbo-root/participants/bob/move"):
                adminMoveCalled = true
                return jsonResponse(
                    for: request,
                    json: #"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"#
                )
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"missing"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "ModServer",
            baseURLString: baseURL.absoluteString,
            identity: "mod",
            displayName: "Mod"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        let loggedIn = await store.authenticateAdmin(token: "synth-admin-token")
        XCTAssertTrue(loggedIn)
        store.setActiveJoinToken("jwt.synthetic.mod-token")

        let bob = MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        let ops = try XCTUnwrap(store.channels.first(where: { $0.id == "ops" }))

        let moved = await store.moveParticipant(bob, to: ops)
        XCTAssertTrue(moved)
        XCTAssertTrue(aclMoveCalled)
        XCTAssertTrue(adminMoveCalled)
        XCTAssertNil(store.moderationError)
    }
}
