import Foundation
import XCTest
@testable import MumboCore

private final class ModerationTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _handler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _handler = newValue
        }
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

final class ModerationTests: XCTestCase {
    private let baseURL = URL(string: "https://mumbo.example.test")!

    override func setUp() {
        super.setUp()
        ModerationTestURLProtocol.handler = nil
    }

    override func tearDown() {
        ModerationTestURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeStubClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModerationTestURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func jsonResponse(
        for request: URLRequest,
        status: Int = 200,
        json: String
    ) -> (HTTPURLResponse, Data) {
        let resp = HTTPURLResponse(
            url: request.url ?? baseURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (resp, Data(json.utf8))
    }

    private func requestBodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    // MARK: - Strict IPv4 / IPv6 CIDR Validator Tests

    func testCIDRValidatorAcceptsAndCanonicalizesValidIPv4AndIPv6() {
        XCTAssertEqual(
            MumboCIDRValidator.validate("203.0.113.10"),
            .success(MumboValidatedCIDR(family: .ipv4, canonicalCIDR: "203.0.113.10/32", prefixLength: 32))
        )
        XCTAssertEqual(
            MumboCIDRValidator.validate("203.0.113.42/24"),
            .success(MumboValidatedCIDR(family: .ipv4, canonicalCIDR: "203.0.113.0/24", prefixLength: 24))
        )
        XCTAssertEqual(
            MumboCIDRValidator.validate("2001:db8::1"),
            .success(MumboValidatedCIDR(family: .ipv6, canonicalCIDR: "2001:db8::1/128", prefixLength: 128))
        )
        XCTAssertEqual(
            MumboCIDRValidator.validate("2001:db8:abcd::1234/32"),
            .success(MumboValidatedCIDR(family: .ipv6, canonicalCIDR: "2001:db8::/32", prefixLength: 32))
        )
        // IPv4-mapped IPv6 unmaps to canonical IPv4 matching server net/netip rules
        XCTAssertEqual(
            MumboCIDRValidator.validate("::ffff:192.0.2.1"),
            .success(MumboValidatedCIDR(family: .ipv4, canonicalCIDR: "192.0.2.1/32", prefixLength: 32))
        )
        XCTAssertEqual(
            MumboCIDRValidator.validate("::ffff:192.0.2.55/120"),
            .success(MumboValidatedCIDR(family: .ipv4, canonicalCIDR: "192.0.2.0/24", prefixLength: 24))
        )
    }

    func testCIDRValidatorRejectsMalformedInputsWithoutZeroCollapse() {
        let invalidInputs: [String] = [
            "",
            "   ",
            ":::",
            "2001:db8:::1",
            "gggg::1",
            "[2001:db8::1]",
            "fe80::1%en0",
            "2001:db8::1/129",
            "2001:db8::1/0",
            "::/0",
            "0.0.0.0/0",
            "::ffff:192.0.2.1/64",
            "::ffff:192.0.2.1/96",
            "999.0.0.1",
            "010.0.0.1",
            "10.1",
            "192.0.2.1/33",
            "192.0.2.1/08",
            "192.0.2.1/abc",
            "not-an-ip",
            "192.0.2.1 /24"
        ]

        for input in invalidInputs {
            let result = MumboCIDRValidator.validate(input)
            switch result {
            case let .success(validated):
                XCTFail("Expected malformed input \(input.debugDescription) to fail, but got \(validated.canonicalCIDR)")
            case .failure:
                break
            }
        }
    }

    func testCIDRMaskedDetection() {
        XCTAssertTrue(MumboCIDRValidator.isMasked("192.0.*.*/24"))
        XCTAssertTrue(MumboCIDRValidator.isMasked("2001:db8::*/32"))
        XCTAssertTrue(MumboCIDRValidator.isMasked("***"))
        XCTAssertFalse(MumboCIDRValidator.isMasked("2001:db8::/32"))
    }

    // MARK: - DTO Serialization & Explicit Null Expiry Patch

    func testAdminUpdateBanRequestEncodesExplicitNullForPermanentClear() throws {
        let clearReq = AdminUpdateBanRequest(
            reason: "Permanent ban",
            expiry: .clearPermanent,
            version: 3
        )
        let clearData = try JSONEncoder().encode(clearReq)
        let clearObj = try XCTUnwrap(JSONSerialization.jsonObject(with: clearData) as? [String: Any])
        XCTAssertTrue(clearObj.keys.contains("expires_at"))
        XCTAssertTrue(clearObj["expires_at"] is NSNull)
        XCTAssertEqual(clearObj["version"] as? Int, 3)

        let unchangedReq = AdminUpdateBanRequest(reason: "Updated reason", expiry: .unchanged, version: 4)
        let unchangedData = try JSONEncoder().encode(unchangedReq)
        let unchangedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: unchangedData) as? [String: Any])
        XCTAssertFalse(unchangedObj.keys.contains("expires_at"))
    }

    // MARK: - ChannelRoleOverrideDraft Isolation

    func testChannelRoleOverrideDraftIsolatesEditsAndDiscardsCleanly() {
        let initial = ChannelRoleOverridesResponse(
            channelID: "ops",
            inheritParent: true,
            overrides: [
                ChannelRoleOverride(
                    roleID: "member",
                    inheritToChildren: true,
                    allow: [.speak],
                    deny: [.screenShare]
                )
            ],
            inheritedOverrides: [
                InheritedChannelRoleOverride(
                    sourceChannelID: "root",
                    override: ChannelRoleOverride(roleID: "guest", inheritToChildren: true, allow: nil, deny: [.speak])
                )
            ],
            version: 5,
            updatedAt: "2026-12-24T12:00:00Z"
        )

        var draft = ChannelRoleOverrideDraft(from: initial)
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.inheritedOverrides.count, 1)

        draft.inheritParent = false
        draft.entries[0].setState(.allow, for: .screenShare)
        draft.addRoleOverride(roleID: "moderator")
        XCTAssertTrue(draft.isDirty)

        let putReq = draft.toPutRequest()
        XCTAssertEqual(putReq.inheritParent, false)
        XCTAssertEqual(putReq.version, 5)
        XCTAssertEqual(putReq.overrides.count, 2)
        XCTAssertEqual(putReq.overrides[0].allow, [.speak, .screenShare])
        XCTAssertNil(putReq.overrides[0].deny)

        draft.discardChanges()
        XCTAssertFalse(draft.isDirty)
        XCTAssertTrue(draft.inheritParent)
        XCTAssertEqual(draft.entries.count, 1)
        XCTAssertEqual(draft.entries[0].state(for: .screenShare), .deny)
    }

    // MARK: - MumboAPIClient Moderation, Ban, User & Role/ACL Contracts

    func testAPIClientBanUpdateSendsIfMatchAndDecodes409VersionConflict() async throws {
        let client = makeStubClient()
        var capturedIfMatch: String?
        var capturedPath: String?

        ModerationTestURLProtocol.handler = { [self] request in
            capturedIfMatch = request.value(forHTTPHeaderField: "If-Match")
            capturedPath = request.url?.path
            return jsonResponse(
                for: request,
                status: 409,
                json: #"{"error":{"code":"version_conflict","message":"ban version mismatch"}}"#
            )
        }

        do {
            _ = try await client.adminUpdateBan(
                id: "ban-42",
                request: AdminUpdateBanRequest(reason: "Updated", expiry: .unchanged, version: 7),
                ifMatchVersion: 7,
                bearerToken: "test-token"
            )
            XCTFail("Expected 409 version_conflict")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isVersionConflict)
            XCTAssertEqual(capturedPath, "/api/v1/admin/bans/ban-42")
            XCTAssertEqual(capturedIfMatch, "\"7\"")
        }
    }

    func testAPIClientChannelRoleOverridesAndUsersEndpointsMatchOpenAPI() async throws {
        let client = makeStubClient()
        var seenRequests: [(method: String, path: String, ifMatch: String?)] = []

        ModerationTestURLProtocol.handler = { [self] request in
            let path = request.url?.path ?? ""
            seenRequests.append((request.httpMethod ?? "", path, request.value(forHTTPHeaderField: "If-Match")))
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/admin/roles"):
                return jsonResponse(for: request, json: #"{"roles":[{"id":"admin","name":"Admin","rank":90,"is_system":true,"allow":["write_acl"],"version":1,"created_at":"2026-12-24T00:00:00Z","updated_at":"2026-12-24T00:00:00Z"}]}"#)
            case ("GET", "/api/v1/admin/channels/ops/role-overrides"):
                return jsonResponse(for: request, json: #"{"channel_id":"ops","inherit_parent":true,"overrides":[],"inherited_overrides":[],"version":2,"updated_at":"2026-12-24T00:00:00Z"}"#)
            case ("PUT", "/api/v1/admin/channels/ops/role-overrides"):
                return jsonResponse(for: request, json: #"{"channel_id":"ops","inherit_parent":false,"overrides":[{"role_id":"member","inherit_to_children":true,"allow":["speak"]}],"inherited_overrides":[],"version":3,"updated_at":"2026-12-24T00:01:00Z","affected_channel_ids":["ops"],"synced_participants":2,"sync_errors":[]}"#)
            case ("DELETE", "/api/v1/admin/users/u-1"):
                return jsonResponse(for: request, json: #"{"deleted":true,"user_id":"u-1","identity":"alice","revoked_sessions":1,"disconnected_rooms":["mumbo-ops"],"sync_errors":[]}"#)
            case ("DELETE", "/api/v1/admin/users/alice/bio"):
                return jsonResponse(for: request, json: #"{"user_id":"alice","had_bio":true,"profile":{"user_id":"alice","bio":"","has_avatar":false}}"#)
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"unexpected route"}}"#)
            }
        }

        let roles = try await client.adminListRoles(bearerToken: "tok")
        XCTAssertEqual(roles.count, 1)
        XCTAssertEqual(roles[0].id, "admin")

        let overrides = try await client.adminGetChannelRoleOverrides(channelID: "ops", bearerToken: "tok")
        XCTAssertEqual(overrides.version, 2)

        let putResp = try await client.adminPutChannelRoleOverrides(
            channelID: "ops",
            request: PutChannelRoleOverridesRequest(
                inheritParent: false,
                overrides: [ChannelRoleOverride(roleID: "member", inheritToChildren: true, allow: [.speak])],
                version: 2
            ),
            ifMatchVersion: 2,
            bearerToken: "tok"
        )
        XCTAssertEqual(putResp.version, 3)
        XCTAssertEqual(putResp.syncedParticipants, 2)

        let delResp = try await client.adminDeleteUser(userID: "u-1", ifMatchVersion: 4, bearerToken: "tok")
        XCTAssertTrue(delResp.deleted)
        XCTAssertEqual(delResp.revokedSessions, 1)

        let bioResp = try await client.adminResetUserBio(userID: "alice", reason: "Policy violation", bearerToken: "tok")
        XCTAssertTrue(bioResp.hadBio)
        XCTAssertEqual(bioResp.profile.bio, "")

        XCTAssertEqual(seenRequests[2].ifMatch, "\"2\"")
        XCTAssertEqual(seenRequests[3].ifMatch, "\"4\"")
    }

    // MARK: - MumboSessionStore Moderation Integration Tests

    @MainActor
    func testSessionStoreRegisteredUserDeleteOnlyUpdatesAfterServerConfirmation() async throws {
        let suiteName = "com.mumbo.mod.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = makeStubClient()
        let store = MumboSessionStore(
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        var failDelete = true
        ModerationTestURLProtocol.handler = { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(for: request, json: #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return jsonResponse(for: request, json: #"{"channels":[{"id":"root","name":"Root","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-24T00:00:00Z"}]}"#)
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[]}"#)
            case ("GET", "/api/v1/admin/users"):
                return jsonResponse(for: request, json: #"{"users":[{"id":"u-1","identity":"bob","display_name":"Bob","roles":["member"],"status":"active","version":2,"created_at":"2026-12-24T00:00:00Z","updated_at":"2026-12-24T00:00:00Z"}],"total":1}"#)
            case ("DELETE", "/api/v1/admin/users/u-1"):
                if failDelete {
                    return jsonResponse(for: request, status: 409, json: #"{"error":{"code":"version_conflict","message":"stale version"}}"#)
                }
                return jsonResponse(for: request, json: #"{"deleted":true,"user_id":"u-1","identity":"bob","revoked_sessions":1,"disconnected_rooms":[],"sync_errors":[]}"#)
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"not found"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: "admin",
            displayName: "Admin"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        await store.refreshRegisteredUsers()
        XCTAssertEqual(store.registeredUsers.count, 1)

        // Failed delete must NOT remove the user from UI state.
        let failed = await store.deleteRegisteredUser(userID: "u-1", expectedVersion: 2)
        if case let .failure(err) = failed {
            XCTAssertTrue(err.isVersionConflict)
        } else {
            XCTFail("Expected conflict error")
        }
        XCTAssertEqual(store.registeredUsers.count, 1)

        // Confirmed delete removes the user from UI state.
        failDelete = false
        let succeeded = await store.deleteRegisteredUser(userID: "u-1", expectedVersion: 2)
        if case let .success(resp) = succeeded {
            XCTAssertTrue(resp.deleted)
        } else {
            XCTFail("Expected confirmed delete")
        }
        XCTAssertEqual(store.registeredUsers.count, 0)
        XCTAssertEqual(store.registeredUsersTotal, 0)
    }

    @MainActor
    func testSessionStoreCreateBanRejectsMalformedIPv6BeforeNetworkCall() async {
        let suiteName = "com.mumbo.mod.ban.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var networkCalled = false
        let client = makeStubClient()
        let store = MumboSessionStore(
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        ModerationTestURLProtocol.handler = { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(for: request, json: #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return jsonResponse(for: request, json: #"{"channels":[{"id":"root","name":"Root","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-24T00:00:00Z"}]}"#)
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[]}"#)
            case ("POST", "/api/v1/admin/bans"):
                networkCalled = true
                return jsonResponse(for: request, status: 500, json: #"{"error":{"code":"unexpected","message":"should not be called"}}"#)
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"not found"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: "admin",
            displayName: "Admin"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)

        let result = await store.createBan(
            identity: nil,
            ipCIDR: "2001:db8:::1",
            reason: "Malformed IPv6",
            expiresAt: nil
        )
        if case let .failure(err) = result {
            XCTAssertFalse(err.isVersionConflict)
        } else {
            XCTFail("Expected malformed IPv6 to fail client-side validation")
        }
        XCTAssertFalse(networkCalled, "Malformed IPv6 CIDR must never be sent to server")
    }

    @MainActor
    func testSessionStoreMoveTargetBarAndPrioritySpeakerToggle() async throws {
        let suiteName = "com.mumbo.mod.move.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockVoiceTransport()
        let client = makeStubClient()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            apiClientFactory: { _ in client }
        )

        var movedTargetChannelID: String?
        ModerationTestURLProtocol.handler = { [self] request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return jsonResponse(for: request, json: #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#)
            case ("GET", "/api/v1/channels"):
                return jsonResponse(for: request, json: #"{"channels":[{"id":"root","name":"Root","room_name":"mumbo-root","description":"","position":0,"max_users":0,"created_at":"2026-12-24T00:00:00Z"},{"id":"ops","parent_id":"root","name":"Ops","room_name":"mumbo-ops","description":"","position":1,"max_users":0,"created_at":"2026-12-24T00:00:00Z"}]}"#)
            case ("GET", "/api/v1/presence"):
                return jsonResponse(for: request, json: #"{"participants":[{"identity":"bob","display_name":"Bob","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-24T00:00:00Z"}]}"#)
            case ("POST", "/api/v1/admin/rooms/mumbo-root/participants/bob/move"):
                if let body = requestBodyData(request),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    movedTargetChannelID = obj["target_channel_id"] as? String
                }
                return jsonResponse(for: request, json: #"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"#)
            default:
                return jsonResponse(for: request, status: 404, json: #"{"error":{"code":"not_found","message":"not found"}}"#)
            }
        }

        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: "admin",
            displayName: "Admin"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        let bob = MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")

        // Begin and cancel Move-to-Channel target bar
        store.beginMoveParticipant(bob)
        XCTAssertEqual(store.moveTargetParticipant?.id, "bob")
        store.cancelMoveParticipant()
        XCTAssertNil(store.moveTargetParticipant)

        // Begin and confirm Move-to-Channel
        store.beginMoveParticipant(bob)
        let ops = try XCTUnwrap(store.channels.first(where: { $0.id == "ops" }))
        let moved = await store.confirmMoveParticipant(to: ops)
        XCTAssertTrue(moved)
        XCTAssertNil(store.moveTargetParticipant)
        XCTAssertEqual(movedTargetChannelID, "ops")

        // Priority Speaker toggle updates override map
        let granted = await store.moderateSetPrioritySpeaker(bob, enabled: true)
        XCTAssertTrue(granted)
        XCTAssertEqual(store.moderatorPrioritySpeakerOverrides["bob"], true)
        let removed = await store.moderateSetPrioritySpeaker(bob, enabled: false)
        XCTAssertTrue(removed)
        XCTAssertEqual(store.moderatorPrioritySpeakerOverrides["bob"], false)
    }
}
