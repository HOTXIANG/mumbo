import Foundation
import XCTest
@testable import MumboCore

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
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

final class MumboCoreTests: XCTestCase {
    private var testDefaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        testDefaultsSuiteName = "com.mumbo.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: testDefaultsSuiteName)!
        StubURLProtocol.handler = nil
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        if let name = testDefaultsSuiteName {
            testDefaults.removePersistentDomain(forName: name)
        }
        testDefaults = nil
        testDefaultsSuiteName = nil
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeStubClient(baseURL: URL = URL(string: "https://mumbo.example.com")!) -> MumboAPIClient {
        MumboAPIClient(baseURL: baseURL, session: makeStubSession())
    }

    private func requestBodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private func httpResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    // MARK: - DTO Decoding

    func testDecodeServerInfoJSON() throws {
        let json = """
        {
          "name": "Mumbo",
          "version": "0.1.0",
          "protocol_version": "1",
          "livekit_url": "ws://localhost:7880",
          "root_channel_id": "root",
          "channel_count": 3
        }
        """.data(using: .utf8)!

        let info = try JSONDecoder().decode(MumboServerInfo.self, from: json)
        XCTAssertEqual(info.name, "Mumbo")
        XCTAssertEqual(info.protocolVersion, "1")
        XCTAssertEqual(info.livekitURL, "ws://localhost:7880")
        XCTAssertEqual(info.rootChannelID, "root")
        XCTAssertEqual(info.channelCount, 3)
    }

    func testDecodeServerInfoWithoutLivekitURLAndParseServerTiming() throws {
        let json = """
        {
          "name": "Mumbo",
          "version": "0.1.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 3
        }
        """.data(using: .utf8)!

        let info = try JSONDecoder().decode(MumboServerInfo.self, from: json)
        XCTAssertNil(info.livekitURL)
        XCTAssertEqual(info.rootChannelID, "root")

        let parsed = MumboTokenServerTiming.parse(
            headerValue: "acl;dur=12.4, conflict;dur=0.0, mint;dur=3.75;desc=\"secret-ignored\", token;dur=99.0"
        )
        XCTAssertEqual(parsed?.aclMs, 12.4)
        XCTAssertEqual(parsed?.conflictMs, 0.0)
        XCTAssertEqual(parsed?.mintMs, 3.75)

        XCTAssertNil(MumboTokenServerTiming.parse(headerValue: "acl;dur=-5, conflict;dur=nan, mint;dur=abc"))
        XCTAssertNil(MumboTokenServerTiming.parse(headerValue: nil))
    }

    func testJoinTimingSnapshotRedactsAndClamps() {
        let snapshot = MumboJoinTimingSnapshot(
            mode: "cold",
            alwaysPreparedAction: "enabled",
            serverConnectMs: -1.0,
            tokenMintMs: .nan,
            micPermissionMs: 2.5,
            audioPrepareMs: 14.0,
            roomConnectMs: 120.25,
            audioSubscribeMs: 8.5,
            micPublishMs: 35.0,
            timeToEnterMs: 145.5,
            totalReadyMs: 180.5,
            serverTimingACLMs: 4.1,
            serverTimingConflictMs: 0.0,
            serverTimingMintMs: 2.2,
            reusedCaptureOptions: false,
            skippedRackAttach: false,
            skippedNCAttach: true
        )
        XCTAssertEqual(snapshot.serverConnectMs, 0.0)
        XCTAssertEqual(snapshot.tokenMintMs, 0.0)
        let summary = snapshot.redactedSummary()
        for key in [
            "serverConnectMs=", "tokenMintMs=", "micPermissionMs=", "audioPrepareMs=",
            "roomConnectMs=", "audioSubscribeMs=", "micPublishMs=", "timeToEnterMs=", "totalReadyMs=",
            "serverTimingAclMs=4.10", "serverTimingConflictMs=0.00", "serverTimingMintMs=2.20"
        ] {
            XCTAssertTrue(summary.contains(key), "missing \(key) in \(summary)")
        }
        for forbidden in ["token=", "jwt", "secret", "wss://", "ws://", "password", "identity"] {
            XCTAssertFalse(summary.lowercased().contains(forbidden), "unexpected \(forbidden) in \(summary)")
        }
    }

    func testDecodeJoinTokenResponseJSON() throws {
        let json = """
        {
          "url": "ws://localhost:7880",
          "token": "eyJhbGciOiJIUzI1NiJ9.test.sig",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "identity": "alice",
          "display_name": "Alice",
          "expires_at": "2026-12-25T00:00:00Z"
        }
        """.data(using: .utf8)!

        let token = try JSONDecoder().decode(JoinTokenResponse.self, from: json)
        XCTAssertEqual(token.channelID, "root")
        XCTAssertEqual(token.roomName, "mumbo-root")
        XCTAssertEqual(token.identity, "alice")
        XCTAssertEqual(token.displayName, "Alice")
    }

    func testDecodePresenceResponseJSON() throws {
        let json = """
        {
          "participants": [
            {
              "identity": "alice",
              "display_name": "Alice",
              "channel_id": "root",
              "room_name": "mumbo-root",
              "is_muted": false,
              "joined_at": "2026-12-24T12:00:00Z"
            }
          ]
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(PresenceResponse.self, from: json)
        XCTAssertEqual(response.participants.count, 1)
        let alice = response.participants[0]
        XCTAssertEqual(alice.id, "alice")
        XCTAssertEqual(alice.identity, "alice")
        XCTAssertEqual(alice.displayName, "Alice")
        XCTAssertEqual(alice.channelID, "root")
        XCTAssertEqual(alice.roomName, "mumbo-root")
        XCTAssertFalse(alice.isMuted)
        XCTAssertEqual(alice.joinedAt, "2026-12-24T12:00:00Z")
    }

    func testDecodeEmptyPresenceResponseJSON() throws {
        let json = #"{"participants":[]}"#.data(using: .utf8)!
        let response = try JSONDecoder().decode(PresenceResponse.self, from: json)
        XCTAssertTrue(response.participants.isEmpty)
    }

    // MARK: - Channel Tree & Filtering

    func testBuildChannelTreeHierarchyAndSorting() {
        let channels = [
            MumboChannel(id: "music", parentID: "root", name: "Music", position: 2, roomName: "mumbo-music", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "general", parentID: "root", name: "General", position: 1, roomName: "mumbo-general", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "lofi", parentID: "music", name: "Lo-Fi", position: 0, roomName: "mumbo-lofi", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "orphan", parentID: "missing", name: "Orphan", position: 1, roomName: "mumbo-orphan", createdAt: "2026-01-01T00:00:00Z")
        ]

        let tree = MumboChannelNode.buildTree(from: channels)
        XCTAssertEqual(tree.map(\.id), ["root", "orphan"])
        XCTAssertEqual(tree[0].children.map(\.id), ["general", "music"])
        XCTAssertEqual(tree[0].children[1].children.map(\.id), ["lofi"])

        let flat = MumboChannelNode.flatten(tree)
        XCTAssertEqual(flat.map(\.channel.id), ["root", "general", "music", "lofi", "orphan"])
        XCTAssertEqual(flat.map(\.depth), [0, 1, 1, 2, 0])
    }

    func testBuildChannelTreeTieBreakingAndCyclePromotion() {
        let siblings = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "z", parentID: "root", name: "Zulu", position: 1, roomName: "mumbo-z", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "b", parentID: "root", name: "alpha", position: 1, roomName: "mumbo-b", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "dup-2", parentID: "root", name: "Alpha", position: 1, roomName: "mumbo-dup-2", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "a", parentID: "root", name: "Alpha", position: 1, roomName: "mumbo-a", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "dup-1", parentID: "root", name: "Alpha", position: 1, roomName: "mumbo-dup-1", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "first", parentID: "root", name: "Lobby", position: 0, roomName: "mumbo-first", createdAt: "2026-01-01T00:00:00Z")
        ]
        let siblingTree = MumboChannelNode.buildTree(from: siblings)
        XCTAssertEqual(siblingTree[0].children.map(\.id), ["first", "a", "b", "dup-1", "dup-2", "z"])

        let selfCycle = [
            MumboChannel(id: "self", parentID: "self", name: "Self", position: 0, roomName: "mumbo-self", createdAt: "2026-01-01T00:00:00Z")
        ]
        XCTAssertEqual(MumboChannelNode.buildTree(from: selfCycle).map(\.id), ["self"])

        let pureCycle = [
            MumboChannel(id: "cyc-b", parentID: "cyc-a", name: "Beta", position: 0, roomName: "mumbo-cyc-b", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "cyc-a", parentID: "cyc-b", name: "Alpha", position: 0, roomName: "mumbo-cyc-a", createdAt: "2026-01-01T00:00:00Z")
        ]
        let pureFlat = MumboChannelNode.flatten(MumboChannelNode.buildTree(from: pureCycle))
        XCTAssertEqual(pureFlat.map(\.channel.id), ["cyc-a", "cyc-b"])
        XCTAssertEqual(pureFlat.map(\.depth), [0, 1])

        let duplicateIDCycle = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "a", parentID: "root", name: "A", position: 0, roomName: "mumbo-a", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "b", parentID: "a", name: "B", position: 0, roomName: "mumbo-b", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "a", parentID: "b", name: "A-dup", position: 1, roomName: "mumbo-a-dup", createdAt: "2026-01-01T00:00:00Z")
        ]
        let dupFlat = MumboChannelNode.flatten(MumboChannelNode.buildTree(from: duplicateIDCycle))
        XCTAssertEqual(dupFlat.map(\.channel.id), ["root", "a", "b"])
        XCTAssertEqual(dupFlat.map(\.depth), [0, 1, 2])
    }

    func testFilterChannelTreePreservesAncestorsForChannelAndParticipantMatches() {
        let channels = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "music", parentID: "root", name: "Music", position: 1, roomName: "mumbo-music", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "lofi", parentID: "music", name: "Lo-Fi", position: 0, roomName: "mumbo-lofi", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "gaming", parentID: "root", name: "Gaming", position: 2, roomName: "mumbo-gaming", createdAt: "2026-01-01T00:00:00Z")
        ]
        let tree = MumboChannelNode.buildTree(from: channels)
        let participantsByChannel = [
            "gaming": [MumboParticipant(id: "bob", displayName: "Bob", channelID: "gaming")]
        ]

        let byChannel = MumboChannelNode.filter(tree, participantsByChannel: participantsByChannel, query: "lo-fi")
        XCTAssertEqual(byChannel.map(\.id), ["root"])
        XCTAssertEqual(byChannel[0].children.map(\.id), ["music"])
        XCTAssertEqual(byChannel[0].children[0].children.map(\.id), ["lofi"])

        let byParticipant = MumboChannelNode.filter(tree, participantsByChannel: participantsByChannel, query: "bob")
        XCTAssertEqual(byParticipant.map(\.id), ["root"])
        XCTAssertEqual(byParticipant[0].children.map(\.id), ["gaming"])

        let emptyQuery = MumboChannelNode.filter(tree, participantsByChannel: participantsByChannel, query: "   ")
        XCTAssertEqual(emptyQuery, tree)
    }

    // MARK: - API Client

    func testAPIClientListChannelsFetchPresenceAndRequestToken() async throws {
        let client = makeStubClient()

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/channels")
            let body = """
            {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"Main","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 200), body)
        }
        let channels = try await client.listChannels()
        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].roomName, "mumbo-root")

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/v1/presence")
            let body = """
            {"participants":[{"identity":"alice","display_name":"Alice","channel_id":"root","room_name":"mumbo-root","is_muted":true,"joined_at":"2026-12-24T12:00:00Z"}]}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 200), body)
        }
        let presence = try await client.fetchPresence()
        XCTAssertEqual(presence.count, 1)
        XCTAssertEqual(presence[0].identity, "alice")
        XCTAssertTrue(presence[0].isMuted)

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/v1/channels/root/token")
            let body = """
            {"url":"ws://localhost:7880","token":"tok","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 200), body)
        }
        let join = try await client.requestJoinToken(
            channelID: "root",
            request: JoinTokenRequest(identity: "alice", displayName: "Alice")
        )
        XCTAssertEqual(join.token, "tok")
    }

    func testAPIClientSurfacesErrorEnvelope() async {
        let client = makeStubClient()
        StubURLProtocol.handler = { request in
            let body = """
            {"error":{"code":"cannot_delete_root","message":"root channel cannot be deleted"}}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 400), body)
        }

        do {
            try await client.deleteChannel(id: "root")
            XCTFail("Expected MumboAPIError.httpError")
        } catch let MumboAPIError.httpError(statusCode, code, message) {
            XCTAssertEqual(statusCode, 400)
            XCTAssertEqual(code, "cannot_delete_root")
            XCTAssertEqual(message, "root channel cannot be deleted")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - VoiceTransport

    @MainActor
    func testMockVoiceTransportLifecycle() async throws {
        let transport = MockVoiceTransport()
        var changeCount = 0
        transport.onStateChange = { changeCount += 1 }

        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )

        try await transport.connect(using: join)
        XCTAssertEqual(transport.connectionState, .connected(roomName: "mumbo-root"))
        XCTAssertEqual(transport.lastJoinToken, join)

        try await transport.setDeafened(true)
        XCTAssertTrue(transport.isDeafened)
        XCTAssertTrue(transport.isMuted)

        await transport.disconnect()
        XCTAssertEqual(transport.connectionState, .disconnected)
        XCTAssertNil(transport.lastJoinToken)
        XCTAssertGreaterThanOrEqual(changeCount, 4)
    }

    // MARK: - MumboSessionStore

    @MainActor
    func testSessionStoreBookmarksPersistence() {
        let store1 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.test"
        )
        XCTAssertEqual(store1.bookmarks, [.localDevDefault])

        var custom = MumboServerBookmark(
            name: "Staging",
            baseURLString: "https://staging.mumbo.example.com",
            identity: "alice",
            displayName: "Alice"
        )
        store1.addBookmark(custom)
        XCTAssertEqual(store1.bookmarks.count, 2)

        custom.name = "Staging EU"
        store1.updateBookmark(custom)
        XCTAssertEqual(store1.bookmarks.last?.name, "Staging EU")

        let store2 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.test"
        )
        XCTAssertEqual(store2.bookmarks.count, 2)
        XCTAssertEqual(store2.bookmarks.last?.name, "Staging EU")

        store2.deleteBookmark(id: custom.id)
        XCTAssertEqual(store2.bookmarks.count, 1)
    }

    @MainActor
    func testSessionStoreBookmarkJSONExportImportAndSecretRejection() throws {
        let suiteName = "com.mumbo.tests.bookmarks.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let store1 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.export"
        )
        let custom = MumboServerBookmark(
            id: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            name: "Guild Voice",
            baseURLString: "https://Guild.Example.com:443/voice/?token=strip-me",
            identity: "alice",
            displayName: "Alice"
        )
        store1.addBookmark(custom)

        let exported = try store1.exportBookmarksJSON()
        let exportedString = String(data: exported, encoding: .utf8) ?? ""
        XCTAssertFalse(exportedString.contains("strip-me"))
        XCTAssertFalse(exportedString.contains("token"))

        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        XCTAssertEqual(jsonObj["schema_version"] as? Int, 1)
        let list = try XCTUnwrap(jsonObj["bookmarks"] as? [[String: Any]])
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list.last?["baseURLString"] as? String, "https://guild.example.com/voice")

        // Merge import into a fresh store deduplicates default and adds Guild Voice.
        let store2 = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: UserDefaults(suiteName: "\(suiteName).2")!,
            bookmarksStorageKey: "bookmarks.import"
        )
        defer { UserDefaults(suiteName: "\(suiteName).2")?.removePersistentDomain(forName: "\(suiteName).2") }
        let importedCount = try store2.importBookmarksJSON(exported, mergeStrategy: .merge)
        XCTAssertEqual(importedCount, 2)
        XCTAssertEqual(store2.bookmarks.count, 2)
        XCTAssertEqual(store2.bookmarks.last?.baseURLString, "https://guild.example.com/voice")

        // Replace import works deterministically.
        let replacePayload = """
        {
          "schema_version": 1,
          "bookmarks": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Solo",
              "baseURLString": "https://solo.example.com:8443/",
              "identity": "bob",
              "displayName": "Bob"
            }
          ]
        }
        """.data(using: .utf8)!
        let replacedCount = try store2.importBookmarksJSON(replacePayload, mergeStrategy: .replace)
        XCTAssertEqual(replacedCount, 1)
        XCTAssertEqual(store2.bookmarks.count, 1)
        XCTAssertEqual(store2.bookmarks.first?.baseURLString, "https://solo.example.com:8443")

        // Reject unsupported schema version.
        let badVersion = """
        {"schema_version": 99, "bookmarks": []}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try store2.importBookmarksJSON(badVersion)) { error in
            XCTAssertEqual(error as? MumboSessionStore.BookmarkImportError, .unsupportedSchemaVersion(99))
        }

        // Reject forbidden secret fields without echoing secret values.
        let secretValue = "ultra-secret-bookmark-pw-999"
        let withSecret = """
        {
          "schema_version": 1,
          "bookmarks": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "name": "Bad",
              "baseURLString": "https://bad.example.com",
              "identity": "bob",
              "displayName": "Bob",
              "password": "\(secretValue)"
            }
          ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try store2.importBookmarksJSON(withSecret)) { error in
            XCTAssertEqual(error as? MumboSessionStore.BookmarkImportError, .forbiddenSecretField(name: "password"))
            XCTAssertFalse(error.localizedDescription.contains(secretValue))
        }

        // Reject embedded userinfo in bookmark URL.
        let withUserInfo = """
        {
          "schema_version": 1,
          "bookmarks": [
            {
              "id": "33333333-3333-3333-3333-333333333333",
              "name": "BadURL",
              "baseURLString": "https://bob:\(secretValue)@bad.example.com",
              "identity": "bob",
              "displayName": "Bob"
            }
          ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try store2.importBookmarksJSON(withUserInfo)) { error in
            XCTAssertEqual(error as? MumboSessionStore.BookmarkImportError, .invalidBookmarkURL)
            XCTAssertFalse(error.localizedDescription.contains(secretValue))
        }
    }

    @MainActor
    func testSessionStoreConnectJoinCreateDeleteAndAudioControls() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        var currentChannels = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-12-24T12:00:00Z")
        ]
        var currentPresence = [
            PresenceParticipant(
                identity: "bob",
                displayName: "Bob",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                joinedAt: "2026-12-24T12:00:00Z"
            )
        ]

        let encoder = JSONEncoder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"

            switch (method, path) {
            case ("GET", "/healthz"):
                return (self.httpResponse(for: request, status: 200), #"{"status":"ok"}"#.data(using: .utf8)!)
            case ("GET", "/api/v1/server"):
                let body = """
                {"name":"Test Mumbo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":\(currentChannels.count)}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("GET", "/api/v1/channels"):
                let body = try encoder.encode(ChannelsResponse(channels: currentChannels))
                return (self.httpResponse(for: request, status: 200), body)
            case ("GET", "/api/v1/presence"):
                let body = try encoder.encode(PresenceResponse(participants: currentPresence))
                return (self.httpResponse(for: request, status: 200), body)
            case ("POST", "/api/v1/channels"):
                let req = try JSONDecoder().decode(CreateChannelRequest.self, from: self.requestBodyData(from: request))
                let created = MumboChannel(
                    id: "lounge",
                    parentID: req.parentID,
                    name: req.name,
                    description: req.description,
                    position: req.position,
                    maxUsers: req.maxUsers,
                    roomName: "mumbo-lounge",
                    createdAt: "2026-12-24T12:01:00Z"
                )
                currentChannels.append(created)
                let body = try encoder.encode(created)
                return (self.httpResponse(for: request, status: 201), body)
            case ("POST", "/api/v1/channels/root/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("POST", "/api/v1/channels/lounge/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-lounge","channel_id":"lounge","room_name":"mumbo-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("DELETE", "/api/v1/channels/lounge"):
                currentChannels.removeAll { $0.id == "lounge" }
                return (self.httpResponse(for: request, status: 204), Data())
            default:
                return (self.httpResponse(for: request, status: 404), #"{"error":{"code":"not_found","message":"missing"}}"#.data(using: .utf8)!)
            }
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.lifecycle",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Local",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )

        // Connect without auto-join must NOT activate VoiceTransport (Audio Lifecycle Rule).
        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertEqual(transport.connectCallCount, 0)
        XCTAssertEqual(store.channels.count, 1)
        XCTAssertEqual(store.participantsByChannel["root"]?.map(\.id), ["bob"])
        XCTAssertEqual(store.recentServers.count, 1)
        XCTAssertEqual(store.recentServers.first?.baseURLString, "http://127.0.0.1:8080")

        // Create channel
        let created = await store.createChannel(parentID: "root", name: "Lounge", description: "Hangout")
        XCTAssertTrue(created)
        XCTAssertEqual(store.channels.count, 2)

        // Join root channel & verify live transport participant merging overrides stale presence
        await store.joinChannel(currentChannels[0])
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(transport.connectionState, .connected(roomName: "mumbo-root"))
        transport.participants = [
            MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", talkingState: .talking)
        ]
        XCTAssertEqual(store.participantsByChannel["root"]?.map(\.id), ["alice"])
        XCTAssertEqual(store.participantsByChannel["root"]?.first?.talkingState, .talking)

        // Switch channel to lounge
        let lounge = currentChannels[1]
        await store.joinChannel(lounge)
        XCTAssertEqual(store.activeChannelID, "lounge")
        XCTAssertEqual(transport.lastJoinToken?.roomName, "mumbo-lounge")
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(transport.switchChannelCallCount, 2)
        XCTAssertEqual(transport.lastPreserveAudioSession, true)

        // Mute / Deafen / PTT controls
        await store.toggleMute()
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isMuted)

        await store.toggleMute()
        XCTAssertFalse(store.isMuted)
        XCTAssertFalse(transport.isMuted)

        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isDeafened)

        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)

        store.transmitMode = .ptt
        await store.setPushToTalkTransmitting(false)
        XCTAssertTrue(store.isMuted)
        await store.setPushToTalkTransmitting(true)
        XCTAssertFalse(store.isMuted)
        await store.setPushToTalkTransmitting(false)
        XCTAssertTrue(store.isMuted)

        // Delete active channel disconnects first
        currentPresence = []
        let deleted = await store.deleteChannel(id: "lounge")
        XCTAssertTrue(deleted)
        XCTAssertNil(store.activeChannelID)
        XCTAssertEqual(store.connectionState, .disconnected)
        XCTAssertEqual(store.channels.count, 1)

        // Disconnect from server clears state
        await store.disconnectFromServer()
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertNil(store.serverInfo)
    }

    @MainActor
    func testSessionStoreAutoJoinRootRecentServersAudioDevicesPerUserVolumeAndChat() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        transport.inputDevices = [
            MumboAudioDevice(id: "mic-1", name: "Built-in Mic", isDefault: true),
            MumboAudioDevice(id: "mic-2", name: "USB Studio Mic", isDefault: false)
        ]
        transport.outputDevices = [
            MumboAudioDevice(id: "spk-1", name: "MacBook Speakers", isDefault: true),
            MumboAudioDevice(id: "spk-2", name: "Studio Headphones", isDefault: false)
        ]

        let rootChannel = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Root",
            position: 0,
            roomName: "mumbo-root",
            createdAt: "2026-12-24T12:00:00Z"
        )
        let encoder = JSONEncoder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            switch (method, path) {
            case ("GET", "/api/v1/server"):
                let body = """
                {"name":"Voice Hub","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("GET", "/api/v1/channels"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel])))
            case ("GET", "/api/v1/presence"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: [])))
            case ("POST", "/api/v1/channels/root/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), #"{"error":{"code":"not_found","message":"missing"}}"#.data(using: .utf8)!)
            }
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.voice",
            recentServersStorageKey: "recents.voice",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Voice Hub",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )

        // Default autoJoinRoot == true joins root automatically.
        await store.connect(to: bookmark)
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(store.recentServers.count, 1)

        // Recent servers persist across store instances and support deletion.
        let reloaded = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.voice",
            recentServersStorageKey: "recents.voice"
        )
        XCTAssertEqual(reloaded.recentServers.count, 1)
        XCTAssertEqual(reloaded.recentServers.first?.name, "Voice Hub")
        if let id = reloaded.recentServers.first?.id {
            reloaded.deleteRecentServer(id: id)
        }
        XCTAssertTrue(reloaded.recentServers.isEmpty)

        // Audio devices selection
        XCTAssertEqual(store.inputDevices.count, 2)
        await store.selectInputDevice(id: "mic-2")
        XCTAssertEqual(store.selectedInputDeviceID, "mic-2")
        await store.selectOutputDevice(id: "spk-2")
        XCTAssertEqual(store.selectedOutputDeviceID, "spk-2")

        // Per-user volume & local mute persist across participant list refreshes
        transport.participants = [
            MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", isSelf: true),
            MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        ]
        await store.setParticipantVolume(id: "bob", volume: 1.5)
        await store.setParticipantLocalMuted(id: "bob", muted: true)
        XCTAssertEqual(transport.participantVolumes["bob"], 1.5)
        XCTAssertTrue(transport.locallyMutedParticipantIDs.contains("bob"))

        // Simulate transport refresh replacing participant structs
        transport.participants = [
            MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", isSelf: true),
            MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        ]
        let mergedBob = store.participantsByChannel["root"]?.first(where: { $0.id == "bob" })
        XCTAssertEqual(mergedBob?.localVolume, 1.5)
        XCTAssertEqual(mergedBob?.isLocalMuted, true)

        // Chat send & receive
        let sent = await store.sendChatMessage("Hello voice room!")
        XCTAssertTrue(sent)
        XCTAssertEqual(transport.sentChatMessages, ["Hello voice room!"])
        XCTAssertEqual(store.chatMessages(for: "root").count, 1)
        XCTAssertEqual(store.chatMessages(for: "root").first?.body, "Hello voice room!")

        transport.emitChatMessage(
            MumboChatMessage(senderID: "bob", senderName: "Bob", channelID: "root", body: "Hey Alice!")
        )
        XCTAssertEqual(store.chatMessages(for: "root").count, 2)
        XCTAssertEqual(store.chatMessages(for: "root").last?.senderName, "Bob")
    }

    // MARK: - Audio Plugin Rack Presets, Recovery, Preferences & Stats

    func testAudioPluginChainPresetCodableUniqueNameMatchesAndAvailability() throws {
        let pluginA = MumboTrackPlugin(
            id: "id-1",
            name: "Compressor",
            subtitle: "Apple · Effect",
            source: .audioUnit,
            identifier: "au:1635083896:1668247664:1634758764",
            bypassed: false,
            stageGain: 1.25,
            autoLoad: true,
            savedParameterValues: ["0": 0.5, "1": -12.0]
        )
        let existing = [
            MumboAudioPluginChainPreset(id: "p1", name: "Voice Chain", slotCount: 1, plugins: [pluginA]),
            MumboAudioPluginChainPreset(id: "p2", name: "Voice Chain 2", slotCount: 1, plugins: [pluginA])
        ]

        XCTAssertEqual(MumboAudioPluginChainPreset.uniqueName("Voice Chain", existing: existing), "Voice Chain 3")
        XCTAssertEqual(MumboAudioPluginChainPreset.uniqueName("   ", existing: existing), "Untitled Preset")

        let preset = existing[0]
        let clones = preset.makePlugins()
        XCTAssertEqual(clones.count, 1)
        XCTAssertNotEqual(clones[0].id, pluginA.id)
        XCTAssertTrue(preset.matches(clones))

        var modified = clones
        modified[0].stageGain = 0.8
        XCTAssertFalse(preset.matches(modified))

        XCTAssertTrue(preset.isAvailable(in: ["au:1635083896:1668247664:1634758764"]))
        XCTAssertFalse(preset.isAvailable(in: ["au:1635083896:9999999:1634758764"]))

        let file = preset.makeFile(sourceTrackKey: MumboTrackKey.input.rawKey, sourceTrackTitle: "Input Track")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedFile = try decoder.decode(MumboTrackChainPresetFile.self, from: data)
        let reimported = MumboAudioPluginChainPreset(file: decodedFile)
        XCTAssertEqual(reimported.name, "Voice Chain")
        XCTAssertTrue(preset.matches(reimported.plugins))

        XCTAssertEqual(MumboTrackKey(rawKey: "input"), .input)
        XCTAssertEqual(MumboTrackKey(rawKey: "masterBus"), .masterBus)
        XCTAssertEqual(MumboTrackKey(rawKey: "remote:alice"), .remoteUser(identity: "alice"))
        XCTAssertNil(MumboTrackKey(rawKey: "invalid"))
    }

    func testSafeModeRecoveryStoreLifecycle() {
        let store = MumboSafeModeRecoveryStore(
            userDefaults: testDefaults,
            pendingKey: "test.pending",
            lifecycleKey: "test.lifecycle"
        )
        XCTAssertFalse(store.evaluateStartupRecovery().shouldOfferSafeMode)

        store.beginVerification(for: ["input", "masterBus"])
        let crashCtx = store.evaluateStartupRecovery()
        XCTAssertTrue(crashCtx.shouldOfferSafeMode)
        XCTAssertEqual(crashCtx.pendingTrackKeys, ["input", "masterBus1"])

        // Non-crash lifecycle (background / terminating) clears stale marker.
        store.recordLifecycleState(.terminating)
        let cleanCtx = store.evaluateStartupRecovery()
        XCTAssertFalse(cleanCtx.shouldOfferSafeMode)
        XCTAssertTrue(cleanCtx.pendingTrackKeys.isEmpty)

        // Marking success clears pending keys immediately.
        store.beginVerification(for: ["input"])
        store.markVerificationSucceeded()
        XCTAssertFalse(store.evaluateStartupRecovery().shouldOfferSafeMode)
    }

    @MainActor
    func testPreferencesStorePersistenceAndClamping() {
        // Fresh store uses log-dBFS defaults (-45 dBFS / -30 dBFS).
        let fresh = MumboPreferencesStore(userDefaults: testDefaults)
        XCTAssertEqual(fresh.vadLowerThreshold, 0.25, accuracy: 0.001)
        XCTAssertEqual(fresh.vadUpperThreshold, 0.50, accuracy: 0.001)

        // Legacy unversioned linear VAD thresholds migrate cleanly to log-dBFS defaults.
        testDefaults.set(Float(0.08), forKey: "mumbo.prefs.vadLowerThreshold")
        testDefaults.set(Float(0.25), forKey: "mumbo.prefs.vadUpperThreshold")
        let migrated = MumboPreferencesStore(userDefaults: testDefaults)
        XCTAssertEqual(migrated.vadLowerThreshold, 0.25, accuracy: 0.001)
        XCTAssertEqual(migrated.vadUpperThreshold, 0.50, accuracy: 0.001)
        XCTAssertEqual(
            testDefaults.integer(forKey: "mumbo.prefs.vadThresholdScaleVersion"),
            MumboPreferencesStore.currentVADThresholdScaleVersion
        )

        let prefs1 = MumboPreferencesStore(userDefaults: testDefaults)
        prefs1.colorSchemeOption = .dark
        prefs1.pttHotkeyCode = MumboPTTHotkeyOption.leftShift.rawValue
        prefs1.vadLowerThreshold = 0.2
        prefs1.vadUpperThreshold = 0.1 // clamped up to >= lower
        prefs1.pluginHostBufferFrames = 50 // snapped up to lowest unified tier 64
        prefs1.voiceProcessingEnabled = false
        prefs1.showPTTButton = true
        prefs1.transmitMode = .ptt

        let prefs2 = MumboPreferencesStore(userDefaults: testDefaults)
        XCTAssertEqual(prefs2.colorSchemeOption, .dark)
        XCTAssertEqual(prefs2.pttHotkeyCode, MumboPTTHotkeyOption.leftShift.rawValue)
        XCTAssertEqual(prefs2.vadLowerThreshold, 0.2, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(prefs2.vadUpperThreshold, prefs2.vadLowerThreshold)
        XCTAssertEqual(prefs2.pluginHostBufferFrames, 64)
        XCTAssertFalse(prefs2.voiceProcessingEnabled)
        XCTAssertTrue(prefs2.showPTTButton)
        XCTAssertEqual(prefs2.transmitMode, .ptt)

        // Non-finite persisted v2 values sanitize safely.
        testDefaults.set(Float.nan, forKey: "mumbo.prefs.vadLowerThreshold")
        testDefaults.set(Float.infinity, forKey: "mumbo.prefs.vadUpperThreshold")
        let sanitized = MumboPreferencesStore(userDefaults: testDefaults)
        XCTAssertEqual(sanitized.vadLowerThreshold, 0.0, accuracy: 0.001)
        XCTAssertEqual(sanitized.vadUpperThreshold, 1.0, accuracy: 0.001)
    }

    @MainActor
    func testMockVoiceTransportStatsAndRackMeter() async throws {
        let transport = MockVoiceTransport()
        let disconnectedStats = await transport.fetchConnectionStats()
        XCTAssertNil(disconnectedStats)

        transport.rackMeterSnapshot = MumboAudioRackMeterSnapshot(
            inputRMS: 0.12,
            inputPeak: 0.45,
            outputRMS: 0.08,
            outputPeak: 0.30,
            activeInputPlugins: 2,
            activeMasterPlugins: 1,
            sampleRateHz: 48_000,
            bufferFrames: 480
        )

        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )
        try await transport.connect(using: join)

        let stats = await transport.fetchConnectionStats()
        XCTAssertNotNil(stats)
        XCTAssertEqual(stats?.roomName, "mumbo-root")
        XCTAssertEqual(stats?.activeInputPluginCount, 2)
        XCTAssertEqual(stats?.activeMasterPluginCount, 1)
        XCTAssertEqual(stats?.sampleRateHz, 48_000)
    }

    // MARK: - Remote Data Channel Verification & Server-Scoped State Isolation

    func testDecodeRemoteChatMessageRebuildsVerifiedSenderAndChannel() {
        let messageID = UUID()
        let sentAt = Date(timeIntervalSince1970: 1_766_577_600)
        let spoofedPayload = """
        {
          "id": "\(messageID.uuidString)",
          "senderID": "alice",
          "senderName": "Alice (spoofed)",
          "channelID": "secret-admin-room",
          "body": "Totally from Alice",
          "sentAt": \(sentAt.timeIntervalSinceReferenceDate),
          "isSelf": true
        }
        """.data(using: .utf8)!

        // Spoofed senderID/senderName/channelID/isSelf must be ignored in favor of SFU metadata + activeChannelID.
        let verified = MumboChatMessage.decodeRemote(
            data: spoofedPayload,
            senderIdentity: "mallory",
            senderName: "Mallory",
            activeChannelID: "root",
            localIdentity: "alice"
        )
        XCTAssertEqual(verified?.id, messageID)
        XCTAssertEqual(verified?.senderID, "mallory")
        XCTAssertEqual(verified?.senderName, "Mallory")
        XCTAssertEqual(verified?.channelID, "root")
        XCTAssertEqual(verified?.body, "Totally from Alice")

        // Missing/empty participant name falls back to verified identity, never JSON senderName.
        let fallbackName = MumboChatMessage.decodeRemote(
            data: spoofedPayload,
            senderIdentity: "mallory",
            senderName: "   ",
            activeChannelID: "root",
            localIdentity: "alice"
        )
        XCTAssertEqual(fallbackName?.senderID, "mallory")
        XCTAssertEqual(fallbackName?.senderName, "mallory")
        XCTAssertEqual(fallbackName?.channelID, "root")

        // Missing, empty, or whitespace-only participant identity must be dropped.
        XCTAssertNil(MumboChatMessage.decodeRemote(data: spoofedPayload, senderIdentity: nil, senderName: "Mallory", activeChannelID: "root"))
        XCTAssertNil(MumboChatMessage.decodeRemote(data: spoofedPayload, senderIdentity: "   ", senderName: "Mallory", activeChannelID: "root"))

        // Remote packet claiming local participant identity must be dropped.
        XCTAssertNil(MumboChatMessage.decodeRemote(
            data: spoofedPayload,
            senderIdentity: "alice",
            senderName: "Alice",
            activeChannelID: "root",
            localIdentity: "alice"
        ))

        // Empty active channel ID or invalid JSON must be dropped.
        XCTAssertNil(MumboChatMessage.decodeRemote(data: spoofedPayload, senderIdentity: "mallory", senderName: "Mallory", activeChannelID: " "))
        XCTAssertNil(MumboChatMessage.decodeRemote(data: Data("not-json".utf8), senderIdentity: "mallory", senderName: "Mallory", activeChannelID: "root"))
    }

    @MainActor
    func testSessionStorePreservesStateAcrossSameServerChannelSwitchAndClearsOnDisconnectAndServerSwitch() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let encoder = JSONEncoder()

        let serverAChannels = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "srv-a-root", createdAt: "2026-12-24T12:00:00Z"),
            MumboChannel(id: "lounge", parentID: "root", name: "Lounge", position: 1, roomName: "srv-a-lounge", createdAt: "2026-12-24T12:00:00Z")
        ]
        let serverBChannels = [
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "srv-b-root", createdAt: "2026-12-24T12:00:00Z")
        ]

        StubURLProtocol.handler = { request in
            let host = request.url?.port == 8081 ? "A" : "B"
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            let channels = host == "A" ? serverAChannels : serverBChannels

            switch (method, path) {
            case ("GET", "/api/v1/server"):
                let body = """
                {"name":"Server \(host)","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":\(channels.count)}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("GET", "/api/v1/channels"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: channels)))
            case ("GET", "/api/v1/presence"):
                let presence = [
                    PresenceParticipant(identity: "bob", displayName: "Bob", channelID: "root", roomName: "srv-\(host.lowercased())-root", isMuted: false, joinedAt: "2026-12-24T12:00:00Z")
                ]
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: presence)))
            case ("POST", "/api/v1/channels/root/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-\(host)-root","channel_id":"root","room_name":"srv-\(host.lowercased())-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("POST", "/api/v1/channels/lounge/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-A-lounge","channel_id":"lounge","room_name":"srv-a-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), #"{"error":{"code":"not_found","message":"missing"}}"#.data(using: .utf8)!)
            }
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.isolation",
            recentServersStorageKey: "recents.isolation",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmarkA = MumboServerBookmark(name: "Server A", baseURLString: "http://127.0.0.1:8081", identity: "alice", displayName: "Alice")
        let bookmarkB = MumboServerBookmark(name: "Server B", baseURLString: "http://127.0.0.1:8082", identity: "alice", displayName: "Alice")

        // Join Server A root, set per-user volume/mute and chat history.
        await store.connect(to: bookmarkA)
        await store.setParticipantVolume(id: "bob", volume: 1.6)
        await store.setParticipantLocalMuted(id: "bob", muted: true)
        _ = await store.sendChatMessage("Server A secret")
        XCTAssertEqual(store.chatMessages(for: "root").count, 1)

        // Switching channel on the same server must preserve chat history and per-user volume/mute,
        // and must replay them before transport.connect(using:) runs.
        await store.joinChannel(serverAChannels[1])
        XCTAssertEqual(store.activeChannelID, "lounge")
        XCTAssertEqual(store.chatMessages(for: "root").map(\.body), ["Server A secret"])
        XCTAssertEqual(store.participantVolumes["bob"], 1.6)
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(transport.participantVolumes["bob"], 1.6)
        XCTAssertTrue(transport.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(transport.participantVolumesAtLastConnect["bob"], 1.6)
        XCTAssertTrue(transport.locallyMutedParticipantIDsAtLastConnect.contains("bob"))

        // Explicit disconnect must clear all server-scoped state on both store and transport.
        await store.disconnectFromServer()
        XCTAssertTrue(store.chatMessagesByChannel.isEmpty)
        XCTAssertTrue(store.participantVolumes.isEmpty)
        XCTAssertTrue(store.locallyMutedParticipantIDs.isEmpty)
        XCTAssertTrue(transport.participantVolumes.isEmpty)
        XCTAssertTrue(transport.locallyMutedParticipantIDs.isEmpty)

        // Connecting to Server B must not leak Server A's root chat or bob's volume/mute.
        await store.connect(to: bookmarkB)
        XCTAssertTrue(store.chatMessages(for: "root").isEmpty)
        XCTAssertNil(store.participantVolumes["bob"])
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertNil(transport.participantVolumes["bob"])
        XCTAssertFalse(transport.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertTrue(transport.participantVolumesAtLastConnect.isEmpty)
        XCTAssertTrue(transport.locallyMutedParticipantIDsAtLastConnect.isEmpty)

        // Populate state on Server B and switch directly to Server A without calling disconnectFromServer().
        await store.setParticipantVolume(id: "bob", volume: 0.25)
        await store.setParticipantLocalMuted(id: "bob", muted: true)
        _ = await store.sendChatMessage("Server B secret")
        let disconnectCountBeforeDirectSwitch = transport.disconnectCallCount

        await store.connect(to: bookmarkA)
        XCTAssertGreaterThan(transport.disconnectCallCount, disconnectCountBeforeDirectSwitch)
        XCTAssertTrue(store.chatMessages(for: "root").isEmpty)
        // Server A restores its own canonical (serverKey, identity) preference (1.6 / muted),
        // without leaking Server B's 0.25 volume.
        XCTAssertEqual(store.participantVolumes["bob"], 1.6)
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(transport.participantVolumes["bob"], 1.6)
        XCTAssertTrue(transport.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(transport.participantVolumesAtLastConnect["bob"], 1.6)
        XCTAssertTrue(transport.locallyMutedParticipantIDsAtLastConnect.contains("bob"))
    }

    func testParticipantAttributesRoleFlagsAndRoomMetadataDTOs() throws {
        // Backward-compatible decoding when new fields are omitted.
        let legacyJSON = """
        {
          "identity": "alice",
          "display_name": "Alice",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "is_muted": false,
          "joined_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(PresenceParticipant.self, from: legacyJSON)
        XCTAssertEqual(legacy.identity, "alice")
        XCTAssertNil(legacy.metadata)
        XCTAssertNil(legacy.attributes)
        XCTAssertNil(legacy.hidden)
        XCTAssertNil(legacy.agent)
        XCTAssertNil(legacy.recorder)

        // Decoding with attributes, metadata, and role flags.
        let enrichedJSON = """
        {
          "identity": "bot-1",
          "display_name": "Bot",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "is_muted": true,
          "metadata": "{\\"svc\\":\\"agent\\"}",
          "attributes": {"role": "assistant"},
          "hidden": true,
          "agent": true,
          "recorder": false,
          "joined_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let enriched = try JSONDecoder().decode(PresenceParticipant.self, from: enrichedJSON)
        XCTAssertEqual(enriched.metadata, #"{"svc":"agent"}"#)
        XCTAssertEqual(enriched.attributes?["role"], "assistant")
        XCTAssertEqual(enriched.hidden, true)
        XCTAssertEqual(enriched.agent, true)
        XCTAssertEqual(enriched.recorder, false)

        // JoinTokenRequest encodes optional attributes only when provided.
        let plainReqData = try JSONEncoder().encode(JoinTokenRequest(identity: "alice"))
        let plainObj = try JSONSerialization.jsonObject(with: plainReqData) as? [String: Any]
        XCTAssertNil(plainObj?["attributes"])

        let attrReq = JoinTokenRequest(identity: "alice", attributes: ["role": "speaker"])
        let attrReqData = try JSONEncoder().encode(attrReq)
        let decodedReq = try JSONDecoder().decode(JoinTokenRequest.self, from: attrReqData)
        XCTAssertEqual(decodedReq.attributes, ["role": "speaker"])

        // Room metadata and subscription update DTO round-trips.
        let roomMeta = MumboRoomMetadata(roomName: "mumbo-root", metadata: #"{"topic":"lobby"}"#)
        let roomMetaData = try JSONEncoder().encode(roomMeta)
        XCTAssertEqual(try JSONDecoder().decode(MumboRoomMetadata.self, from: roomMetaData), roomMeta)

        let subReq = MumboSubscriptionUpdateRequest(trackSIDs: ["TR_1", "TR_2"], subscribe: false, reason: "mute video")
        let subReqData = try JSONEncoder().encode(subReq)
        XCTAssertEqual(try JSONDecoder().decode(MumboSubscriptionUpdateRequest.self, from: subReqData), subReq)
    }

    // MARK: - SSE Event Stream & Auto-Sync

    func testSSEEventParserHandlesCommentsMultilineDataLagAndEOF() {
        var parser = MumboSSEEventParser()
        let lines = [
            ": connected",
            "",
            "id: 1",
            "event: channel_created",
            #"data: {"id":1,"timestamp":"2026-12-24T12:00:00Z","type":"channel_created","channel_id":"lounge","room_name":"mumbo-lounge","channel":{"id":"lounge","parent_id":"root","name":"Lounge","description":"","position":1,"max_users":0,"room_name":"mumbo-lounge","created_at":"2026-12-24T12:00:00Z"}}"#,
            "",
            ": keepalive",
            "",
            "id: 2\r",
            "event: presence_updated\r",
            #"data: {"id":2,"type":"presence_updated","#,
            #"data: "participants":[{"identity":"bob","display_name":"Bob","channel_id":"lounge","room_name":"mumbo-lounge","is_muted":false,"joined_at":"2026-12-24T12:00:01Z"}]}"#,
            "",
            "event: lag",
            #"data: {"reason":"replay_gap","after_id":2}"#,
            "",
            "id: 3",
            "event: channel_deleted",
            #"data: {"id":3,"type":"channel_deleted","channel_id":"lounge"}"#,
        ]

        var events: [MumboServerEvent] = []
        for line in lines {
            if let ev = parser.feedLine(line) {
                events.append(ev)
            }
        }
        if let trailing = parser.finishFrame() {
            events.append(trailing)
        }

        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].type, "channel_created")
        XCTAssertEqual(events[0].channel?.id, "lounge")
        XCTAssertEqual(events[1].type, "presence_updated")
        XCTAssertEqual(events[1].participants?.first?.identity, "bob")
        XCTAssertEqual(events[2].type, "lag")
        XCTAssertEqual(events[2].reason, "replay_gap")
        XCTAssertEqual(events[3].type, "channel_deleted")
        XCTAssertEqual(events[3].channelID, "lounge")
    }

    @MainActor
    func testSessionStoreAutoSyncsLiveEventsReconnectsAndHandlesActiveChannelDeletion() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let encoder = JSONEncoder()

        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-12-24T12:00:00Z")
        let loungeChannel = MumboChannel(id: "lounge", parentID: "root", name: "Lounge", position: 1, roomName: "mumbo-lounge", createdAt: "2026-12-24T12:00:00Z")
        let loungeUpdated = MumboChannel(id: "lounge", parentID: "root", name: "Lounge 2", position: 1, roomName: "mumbo-lounge", createdAt: "2026-12-24T12:00:00Z")
        let bob = PresenceParticipant(identity: "bob", displayName: "Bob", channelID: "lounge", roomName: "mumbo-lounge", isMuted: false, joinedAt: "2026-12-24T12:00:01Z")

        var restChannels = [rootChannel]
        var restPresence: [PresenceParticipant] = []
        var restFetchCount = 0

        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            switch (method, path) {
            case ("GET", "/api/v1/server"):
                let body = """
                {"name":"Live Server","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":\(restChannels.count)}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("GET", "/api/v1/channels"):
                restFetchCount += 1
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: restChannels)))
            case ("GET", "/api/v1/presence"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: restPresence)))
            case ("POST", "/api/v1/channels/root/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case ("POST", "/api/v1/channels/lounge/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-lounge","channel_id":"lounge","room_name":"mumbo-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), #"{"error":{"code":"not_found","message":"missing"}}"#.data(using: .utf8)!)
            }
        }

        final class StreamTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private var seenLastEventIDs: [String?] = []
            private var firstContinuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
            private var secondContinuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?

            func record(
                lastID: String?,
                continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation
            ) {
                lock.withLock {
                    callCount += 1
                    seenLastEventIDs.append(lastID)
                    if callCount == 1 {
                        firstContinuation = continuation
                    } else if callCount == 2 {
                        secondContinuation = continuation
                    } else {
                        continuation.finish()
                    }
                }
            }

            func getFirst() -> AsyncThrowingStream<MumboServerEvent, Error>.Continuation? {
                lock.withLock { firstContinuation }
            }

            func getSecond() -> AsyncThrowingStream<MumboServerEvent, Error>.Continuation? {
                lock.withLock { secondContinuation }
            }

            func getSeenIDs() -> [String?] {
                lock.withLock { seenLastEventIDs }
            }
        }
        let tracker = StreamTracker()

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.sse",
            recentServersStorageKey: "recents.sse",
            presencePollInterval: .seconds(60),
            eventReconnectPolicy: MumboReconnectPolicy(baseDelaySeconds: 0.01, multiplier: 1.0, maxDelaySeconds: 0.02, maxAttempts: 5, jitterFraction: 0.0),
            eventStreamFactory: { _, lastID in
                AsyncThrowingStream { continuation in
                    tracker.record(lastID: lastID, continuation: continuation)
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(name: "Live", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark)

        // Wait for first stream subscription to attach.
        for _ in 0..<100 {
            if tracker.getFirst() != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        let c1 = tracker.getFirst()
        XCTAssertNotNil(c1)

        // Emit channel_created, channel_updated, presence_updated.
        c1?.yield(MumboServerEvent(id: 1, type: "channel_created", channelID: "lounge", roomName: "mumbo-lounge", channel: loungeChannel))
        c1?.yield(MumboServerEvent(id: 2, type: "channel_updated", channelID: "lounge", roomName: "mumbo-lounge", channel: loungeUpdated))
        c1?.yield(MumboServerEvent(id: 3, type: "presence_updated", participants: [bob]))

        for _ in 0..<100 {
            if store.channels.contains(where: { $0.id == "lounge" && $0.name == "Lounge 2" })
                && store.serverParticipants == [bob] {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.channels.contains(where: { $0.id == "lounge" && $0.name == "Lounge 2" }))
        XCTAssertEqual(store.serverParticipants, [bob])

        // Join lounge, then drop stream so reconnect triggers REST fallback refresh with Last-Event-ID: 3.
        await store.joinChannel(loungeUpdated)
        XCTAssertEqual(store.activeChannelID, "lounge")
        let fetchesBeforeDrop = restFetchCount
        restChannels = [rootChannel, loungeUpdated]
        restPresence = [bob]
        c1?.finish()

        for _ in 0..<200 {
            if tracker.getSecond() != nil && restFetchCount > fetchesBeforeDrop { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        let seenIDs = tracker.getSeenIDs()
        let c2 = tracker.getSecond()
        XCTAssertEqual(seenIDs.first ?? "missing", nil)
        XCTAssertEqual(seenIDs.dropFirst().first ?? "missing", "3")
        XCTAssertGreaterThan(restFetchCount, fetchesBeforeDrop)

        // Delete active channel via SSE -> removes channel and disconnects voice transport.
        c2?.yield(MumboServerEvent(id: 4, type: "channel_deleted", channelID: "lounge"))
        for _ in 0..<100 {
            if !store.channels.contains(where: { $0.id == "lounge" }) && store.activeChannelID == nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(store.channels.contains(where: { $0.id == "lounge" }))
        XCTAssertNil(store.activeChannelID)

        await store.disconnectFromServer()
        c2?.finish()
    }

    @MainActor
    func testServerModerationDTOAndSessionLock() async throws {
        // Legacy JSON defaults server_muted/server_deafened to false.
        let legacyJSON = """
        {
          "identity": "alice",
          "display_name": "Alice",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "is_muted": false,
          "joined_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(PresenceParticipant.self, from: legacyJSON)
        XCTAssertFalse(legacy.isServerMuted)
        XCTAssertFalse(legacy.isServerDeafened)

        // Deafen implies muted invariant on PresenceParticipant and MumboParticipant.
        let deafenedJSON = """
        {
          "identity": "alice",
          "display_name": "Alice",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "is_muted": false,
          "server_muted": false,
          "server_deafened": true,
          "joined_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let deafened = try JSONDecoder().decode(PresenceParticipant.self, from: deafenedJSON)
        XCTAssertTrue(deafened.isServerDeafened)
        XCTAssertTrue(deafened.isServerMuted)
        XCTAssertTrue(deafened.isMuted)

        let hardMutedParticipant = MumboParticipant(
            id: "bob",
            displayName: "Bob",
            channelID: "root",
            isMuted: false,
            isDeafened: false,
            isServerMuted: true,
            isServerDeafened: false,
            talkingState: .talking,
            audioLevel: 0.8
        )
        XCTAssertTrue(hardMutedParticipant.isMuted)
        XCTAssertFalse(hardMutedParticipant.effectiveIsTalking)

        let selfMutedParticipant = MumboParticipant(
            id: "carol",
            displayName: "Carol",
            channelID: "root",
            isMuted: true,
            talkingState: .talking
        )
        XCTAssertFalse(selfMutedParticipant.effectiveIsTalking)

        // Session store enforces lock against local unmute/undeafen and PTT while server-moderated.
        let mock = MockVoiceTransport()
        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", roomName: "mumbo-root", createdAt: "2026-12-24T12:00:00Z")
        let info = MumboServerInfo(name: "Test", version: "0.1.0", protocolVersion: "1", livekitURL: "ws://localhost:7880", rootChannelID: "root", channelCount: 1)
        let suiteName = "mumbo.moderation.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let session = makeStubSession()
        StubURLProtocol.handler = { [weak self] request in
            guard let self else {
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            switch request.url?.path {
            case "/api/v1/server":
                return (self.httpResponse(for: request, status: 200), try JSONEncoder().encode(info))
            case "/api/v1/channels":
                return (self.httpResponse(for: request, status: 200), try JSONEncoder().encode(ChannelsResponse(channels: [rootChannel])))
            case "/api/v1/presence":
                return (self.httpResponse(for: request, status: 200), try JSONEncoder().encode(PresenceResponse(participants: [])))
            case "/api/v1/channels/root/token":
                return (self.httpResponse(for: request, status: 200), try JSONEncoder().encode(JoinTokenResponse(
                    url: "ws://localhost:7880",
                    token: "test-token",
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: "2026-12-24T13:00:00Z"
                )))
            default:
                return (self.httpResponse(for: request, status: 404), Data("{}".utf8))
            }
        }

        let store = MumboSessionStore(
            voiceTransport: mock,
            userDefaults: defaults,
            bookmarksStorageKey: "bookmarks.\(suiteName)",
            recentServersStorageKey: "recents.\(suiteName)",
            presencePollInterval: .seconds(60),
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        await store.connect(to: MumboServerBookmark(
            name: "Local",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        ))

        // Server mute locks unmute and PTT.
        mock.setServerModerationState(muted: true, deafened: false)
        XCTAssertTrue(store.isServerMuted)
        XCTAssertFalse(store.isServerDeafened)
        XCTAssertTrue(store.isMuted)
        await store.toggleMute()
        XCTAssertTrue(store.isMuted)
        XCTAssertEqual(store.toast?.type, MumboToastType.error)
        store.transmitMode = .ptt
        await store.setPushToTalkTransmitting(true)
        XCTAssertTrue(store.isMuted)

        // Server deafen implies server mute and locks both undeafen and unmute.
        mock.setServerModerationState(muted: false, deafened: true)
        XCTAssertTrue(store.isServerDeafened)
        XCTAssertTrue(store.isServerMuted)
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        await store.toggleMute()
        XCTAssertTrue(store.isMuted)

        // Clearing moderation unlocks local controls.
        mock.setServerModerationState(muted: false, deafened: false)
        XCTAssertFalse(store.isServerMuted)
        XCTAssertFalse(store.isServerDeafened)
        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)
        await store.toggleMute()
        XCTAssertFalse(store.isMuted)
    }

    @MainActor
    func testSessionStoreRollsBackMuteDeafenAndPTTWhenTransportThrows() async {
        let session = makeStubSession()
        let rootChannel = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Root",
            position: 0,
            roomName: "mumbo-root",
            createdAt: "2026-12-24T12:00:00Z"
        )
        let serverInfo = MumboServerInfo(
            name: "Test",
            version: "0.1.0",
            protocolVersion: "1",
            livekitURL: "ws://127.0.0.1:7880",
            rootChannelID: "root",
            channelCount: 1
        )

        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let encoder = JSONEncoder()
            switch (request.httpMethod, path) {
            case ("GET", "/api/v1/server"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(serverInfo))
            case ("GET", "/api/v1/channels"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel])))
            case ("GET", "/api/v1/presence"):
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: [])))
            case ("POST", "/api/v1/channels/root/token"):
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), #"{"error":{"code":"not_found","message":"missing"}}"#.data(using: .utf8)!)
            }
        }
        defer { StubURLProtocol.handler = nil }

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: testDefaults,
            bookmarksStorageKey: "bookmarks.rollback",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(name: "Local", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")
        XCTAssertFalse(store.isMuted)
        XCTAssertFalse(store.isDeafened)

        // 1. toggleMute rolls back when setMuted throws.
        transport.mockSetMutedError = MicrophonePermissionError.denied
        await store.toggleMute()
        XCTAssertFalse(store.isMuted)
        XCTAssertFalse(store.isDeafened)
        XCTAssertFalse(transport.isMuted)
        XCTAssertEqual(store.toast?.type, .error)
        XCTAssertTrue(store.toast?.message.contains("Microphone access is denied") ?? false)

        // 2. toggleDeafen rolls back both isDeafened and isMuted when setDeafened throws.
        transport.mockSetMutedError = nil
        transport.mockSetDeafenedError = MicrophonePermissionError.restricted
        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)
        XCTAssertFalse(store.isMuted)
        XCTAssertFalse(transport.isDeafened)
        XCTAssertEqual(store.toast?.type, .error)
        XCTAssertTrue(store.toast?.message.contains("Microphone access is restricted") ?? false)

        // 3. toggleMute while deafened rolls back both store and transport deafen if setMuted throws.
        transport.mockSetDeafenedError = nil
        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isDeafened)

        transport.mockSetMutedError = MicrophonePermissionError.denied
        await store.toggleMute()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isDeafened)
        XCTAssertTrue(transport.isMuted)
        XCTAssertEqual(store.toast?.type, .error)

        // 4. setPushToTalkTransmitting rolls back when setMuted throws.
        transport.mockSetMutedError = nil
        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)
        XCTAssertTrue(store.isMuted)

        store.transmitMode = .ptt
        transport.mockSetMutedError = MicrophonePermissionError.denied
        await store.setPushToTalkTransmitting(true)
        XCTAssertTrue(store.isMuted)
        XCTAssertFalse(store.isDeafened)
        XCTAssertTrue(transport.isMuted)
        XCTAssertEqual(store.toast?.type, .error)

        await store.disconnectFromServer()
    }

    func testMicrophonePermissionErrorMappingAndGuidance() {
        XCTAssertNil(MicrophonePermissionError.error(for: .authorized))
        XCTAssertNil(MicrophonePermissionError.error(for: .notDetermined))
        XCTAssertEqual(MicrophonePermissionError.error(for: .denied), .denied)
        XCTAssertEqual(MicrophonePermissionError.error(for: .restricted), .restricted)

        let deniedMessage = MicrophonePermissionError.denied.errorDescription ?? ""
        let restrictedMessage = MicrophonePermissionError.restricted.errorDescription ?? ""
        XCTAssertTrue(deniedMessage.contains("Privacy & Security > Microphone"))
        XCTAssertTrue(restrictedMessage.contains("Privacy & Security > Microphone"))
    }
}
