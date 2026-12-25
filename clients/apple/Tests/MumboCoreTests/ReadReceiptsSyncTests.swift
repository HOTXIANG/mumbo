import Foundation
import Testing
@testable import MumboCore

private final class ReadReceiptsMockURLProtocol: URLProtocol, @unchecked Sendable {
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

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let req = request
        let rec = RecordedRequest(
            method: req.httpMethod ?? "GET",
            path: req.url?.path ?? "",
            query: req.url?.query,
            authorization: req.value(forHTTPHeaderField: "Authorization"),
            body: Self.readBody(from: req)
        )
        Self.lock.lock()
        Self.recorded.append(rec)
        let activeHandler = Self.handler
        Self.lock.unlock()

        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let (response, data) = try activeHandler(req)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

private func makeMockAPIClient(baseURL: URL = URL(string: "https://mumbo.example.test")!) -> MumboAPIClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ReadReceiptsMockURLProtocol.self]
    let session = URLSession(configuration: config)
    return MumboAPIClient(baseURL: baseURL, session: session)
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    interval: Duration = .milliseconds(5),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}

@Suite("Read receipts schema, header-only SSE auth, and session sync", .serialized)
struct ReadReceiptsSyncTests {
    @Test("Decodes v2 read-receipt DTOs verbatim and omits unread_count on PeerReadReceipt and SSE")
    func decodesV2ReadReceiptDTOs() throws {
        let channelJSON = """
        {
          "id": "ch-1",
          "parent_id": "root",
          "name": "General",
          "description": "Main room",
          "position": 0,
          "max_users": 0,
          "room_name": "mumbo-ch-1",
          "created_at": "2026-12-26T00:00:00Z",
          "unread_count": 4,
          "last_read_message_id": "msg-10"
        }
        """.data(using: .utf8)!
        let channel = try JSONDecoder().decode(MumboChannel.self, from: channelJSON)
        #expect(channel.unreadCount == 4)
        #expect(channel.lastReadMessageID == "msg-10")

        let cursorsJSON = """
        {
          "channel_id": "ch-1",
          "read_cursors": [
            {
              "identity": "alice",
              "channel_id": "ch-1",
              "last_read_message_id": "msg-12",
              "last_read_seq": 12,
              "unread_count": 0,
              "updated_at": "2026-12-26T01:00:00Z"
            }
          ],
          "total_readers": 1
        }
        """.data(using: .utf8)!
        let cursorsResp = try JSONDecoder().decode(MumboChannelReadCursorsResponse.self, from: cursorsJSON)
        #expect(cursorsResp.channelID == "ch-1")
        #expect(cursorsResp.totalReaders == 1)
        #expect(cursorsResp.readCursors.first?.lastReadSeq == 12)

        let dmListJSON = """
        {
          "messages": [],
          "has_more": false,
          "self_cursor": {
            "identity": "me",
            "peer_identity": "alice",
            "last_read_message_id": "dm-9",
            "last_read_seq": 9,
            "unread_count": 2,
            "updated_at": "2026-12-26T01:01:00Z"
          },
          "peer_cursor": {
            "identity": "alice",
            "last_read_message_id": "dm-8",
            "last_read_seq": 8,
            "updated_at": "2026-12-26T01:00:30Z"
          }
        }
        """.data(using: .utf8)!
        let dmList = try JSONDecoder().decode(DirectMessageListResponse.self, from: dmListJSON)
        #expect(dmList.selfCursor?.unreadCount == 2)
        #expect(dmList.peerCursor?.identity == "alice")
        #expect(dmList.peerCursor?.lastReadSeq == 8)

        let encodedPeer = try JSONEncoder().encode(dmList.peerCursor!)
        let encodedPeerDict = try JSONSerialization.jsonObject(with: encodedPeer) as? [String: Any]
        #expect(encodedPeerDict?["unread_count"] == nil)

        var parser = MumboSSEEventParser()
        // DM read_cursor_updated omits the `id:` line.
        #expect(parser.feedLine("event: read_cursor_updated") == nil)
        let line = #"data: {"timestamp":"2026-12-26T01:02:00Z","type":"read_cursor_updated","identity":"alice","read_cursor":{"scope":"direct","identity":"alice","peer_identity":"me","last_read_message_id":"dm-10","last_read_seq":10,"updated_at":"2026-12-26T01:02:00Z"}}"#
        #expect(parser.feedLine(line) == nil)
        let event = parser.feedLine("")
        #expect(event?.id == nil)
        #expect(event?.type == "read_cursor_updated")
        #expect(event?.readCursor?.scope == "direct")
        #expect(event?.readCursor?.identity == "alice")
        #expect(event?.readCursor?.peerIdentity == "me")
        #expect(event?.readCursor?.lastReadSeq == 10)

        let encodedPayload = try JSONEncoder().encode(event!.readCursor!)
        let encodedPayloadDict = try JSONSerialization.jsonObject(with: encodedPayload) as? [String: Any]
        #expect(encodedPayloadDict?["unread_count"] == nil)
    }

    @Test("SSE event stream request sends Bearer token in header ONLY and never in query string")
    func eventStreamUsesHeaderOnlyBearerAuth() throws {
        let client = MumboAPIClient(baseURL: URL(string: "https://mumbo.example.test")!)
        let token = "synthetic-join-jwt-never-query"
        let authed = try client.makeEventStreamRequest(lastEventID: "42", bearerToken: token)
        #expect(authed.url?.path == "/api/v1/events")
        #expect(authed.url?.query == nil)
        #expect(!(authed.url?.absoluteString.contains(token) ?? true))
        #expect(authed.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        #expect(authed.value(forHTTPHeaderField: "Last-Event-ID") == "42")

        let unauthed = try client.makeEventStreamRequest(lastEventID: nil, bearerToken: nil)
        #expect(unauthed.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(unauthed.url?.query == nil)
    }

    @Test("API client hits exact #523 routes for channels, read-cursors, and direct-messages")
    func apiClientUsesExactReadReceiptRoutes() async throws {
        defer { ReadReceiptsMockURLProtocol.reset() }
        ReadReceiptsMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z","unread_count":3,"last_read_message_id":"m1"}]}"#
            case ("GET", "/api/v1/channels/ch-1/read-cursors"):
                json = #"{"channel_id":"ch-1","read_cursors":[],"total_readers":0}"#
            case ("GET", "/api/v1/direct-messages/alice/read-cursor"),
                 ("PUT", "/api/v1/direct-messages/alice/read-cursor"):
                json = #"{"peer_identity":"alice","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-2","last_read_seq":2,"unread_count":0},"peer_cursor":{"identity":"alice","last_read_message_id":"dm-1","last_read_seq":1}}"#
            default:
                json = #"{}"#
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        let client = makeMockAPIClient()
        let token = "tok-123"
        let channels = try await client.listChannels(bearerToken: token)
        #expect(channels.first?.unreadCount == 3)
        _ = try await client.listChannelReadCursors(channelID: "ch-1", bearerToken: token)
        let getDM = try await client.getDirectReadCursor(peerIdentity: "alice", bearerToken: token)
        #expect(getDM.peerCursor?.lastReadMessageID == "dm-1")
        let putDM = try await client.setDirectReadCursor(
            peerIdentity: "alice",
            request: SetReadCursorRequest(lastReadMessageID: "dm-2"),
            bearerToken: token
        )
        #expect(putDM.selfCursor.lastReadSeq == 2)

        let recorded = ReadReceiptsMockURLProtocol.requests()
        #expect(recorded.count == 4)
        for req in recorded {
            #expect(req.authorization == "Bearer \(token)")
            #expect(req.query == nil || !(req.query!.contains("identity")))
        }
        #expect(recorded.map(\.path) == [
            "/api/v1/channels",
            "/api/v1/channels/ch-1/read-cursors",
            "/api/v1/direct-messages/alice/read-cursor",
            "/api/v1/direct-messages/alice/read-cursor"
        ])
    }

    @Test("Policy enforces fail-closed DM SSE privacy, monotonicity, and non-self counts")
    func policyGuards() {
        let authorizedIncoming = MumboReadCursorEventPayload(
            scope: "direct",
            identity: "alice",
            peerIdentity: "me",
            lastReadMessageID: "dm-3",
            lastReadSeq: 3,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        let unauthorized = MumboReadCursorEventPayload(
            scope: "direct",
            identity: "mallory",
            peerIdentity: "bob",
            lastReadMessageID: "dm-9",
            lastReadSeq: 9,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        #expect(MumboReadReceiptPolicy.isAuthorizedDirectEvent(authorizedIncoming, localIdentity: "me"))
        #expect(!MumboReadReceiptPolicy.isAuthorizedDirectEvent(authorizedIncoming, localIdentity: nil))
        #expect(!MumboReadReceiptPolicy.isAuthorizedDirectEvent(unauthorized, localIdentity: "me"))

        #expect(MumboReadReceiptPolicy.shouldAdvance(currentMessageID: nil, currentSeq: nil, candidateMessageID: "m1", candidateSeq: 1))
        #expect(MumboReadReceiptPolicy.shouldAdvance(currentMessageID: "m1", currentSeq: 1, candidateMessageID: "m2", candidateSeq: 2))
        #expect(!MumboReadReceiptPolicy.shouldAdvance(currentMessageID: "m2", currentSeq: 2, candidateMessageID: "m2", candidateSeq: 2))
        #expect(!MumboReadReceiptPolicy.shouldAdvance(currentMessageID: "m2", currentSeq: 2, candidateMessageID: "m1", candidateSeq: 1))

        let cursors = [
            MumboReadCursor(identity: "me", channelID: "c", lastReadMessageID: "m5", lastReadSeq: 5, unreadCount: 0, updatedAt: ""),
            MumboReadCursor(identity: "alice", channelID: "c", lastReadMessageID: "m5", lastReadSeq: 5, unreadCount: 0, updatedAt: ""),
            MumboReadCursor(identity: "bob", channelID: "c", lastReadMessageID: "m4", lastReadSeq: 4, unreadCount: 0, updatedAt: "")
        ]
        #expect(MumboReadReceiptPolicy.channelReaderCount(cursors: cursors, messageID: "m4", messageSeq: 4, excludingIdentity: "me") == 2)
        #expect(MumboReadReceiptPolicy.channelReaderCount(cursors: cursors, messageID: "m5", messageSeq: 5, excludingIdentity: "me") == 1)
    }

    @Test("Session store debounces monotonic PUTs, isolates DM SSE, restarts SSE on token rotation, and clears on disconnect")
    @MainActor
    func sessionStoreReadReceiptLifecycle() async throws {
        defer { ReadReceiptsMockURLProtocol.reset() }
        ReadReceiptsMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                json = #"{"server_id":"srv-test","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z","unread_count":2,"last_read_message_id":"m1"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[]}"#
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                json = #"{"identity":"me","channel_id":"root","last_read_message_id":"m5","last_read_seq":5,"unread_count":0,"updated_at":"2026-12-26T00:01:00Z"}"#
            default:
                json = #"{}"#
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        final class StreamBox: @unchecked Sendable {
            let lock = NSLock()
            var tokens: [String?] = []
            var continuations: [AsyncThrowingStream<MumboServerEvent, Error>.Continuation] = []
        }
        let box = StreamBox()
        let suiteName = "ReadReceiptsSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            readCursorDebounceDuration: .milliseconds(30),
            authenticatedEventStreamFactory: { _, _, bearerToken in
                AsyncThrowingStream { continuation in
                    box.lock.lock()
                    box.tokens.append(bearerToken)
                    box.continuations.append(continuation)
                    box.lock.unlock()
                }
            },
            apiClientFactory: { makeMockAPIClient(baseURL: $0) }
        )

        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://mumbo.example.test",
            identity: "me",
            displayName: "Me"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        #expect(store.unreadCount(forChannel: "root") == 2)

        // Setting a join token restarts SSE with header-only bearer token.
        store.setActiveJoinToken("jwt-alpha")
        let tokenSeen = await waitUntil {
            box.lock.withLock { box.tokens.contains("jwt-alpha") }
        }
        #expect(tokenSeen)
        let latestContinuation = box.lock.withLock { box.continuations.last }

        // Emit authorized DM receipt and unauthorized third-party DM receipt.
        latestContinuation?.yield(
            MumboServerEvent(
                id: nil,
                timestamp: "2026-12-26T00:02:00Z",
                type: "read_cursor_updated",
                identity: "mallory",
                readCursor: MumboReadCursorEventPayload(
                    scope: "direct",
                    identity: "mallory",
                    peerIdentity: "bob",
                    lastReadMessageID: "dm-99",
                    lastReadSeq: 99,
                    updatedAt: "2026-12-26T00:02:00Z"
                )
            )
        )
        latestContinuation?.yield(
            MumboServerEvent(
                id: nil,
                timestamp: "2026-12-26T00:02:01Z",
                type: "read_cursor_updated",
                identity: "alice",
                readCursor: MumboReadCursorEventPayload(
                    scope: "direct",
                    identity: "alice",
                    peerIdentity: "me",
                    lastReadMessageID: "dm-4",
                    lastReadSeq: 4,
                    updatedAt: "2026-12-26T00:02:01Z"
                )
            )
        )
        let dmReceiptApplied = await waitUntil {
            store.directPeerReceipt(for: "alice")?.lastReadSeq == 4
        }
        #expect(dmReceiptApplied)
        #expect(store.directPeerReceipt(for: "mallory") == nil)
        #expect(store.directPeerReceipt(for: "alice")?.lastReadSeq == 4)

        // Rapid debounced schedule collapses to a single monotonic PUT and ignores regressions.
        store.scheduleMarkChannelRead(channelID: "root", messageID: "m3", seq: 3)
        store.scheduleMarkChannelRead(channelID: "root", messageID: "m5", seq: 5)
        let firstPutDone = await waitUntil {
            store.unreadCount(forChannel: "root") == 0
                && ReadReceiptsMockURLProtocol.requests().contains { $0.method == "PUT" && $0.path == "/api/v1/channels/root/read-cursor" }
        }
        #expect(firstPutDone)
        // Regression and duplicate schedules must not emit another PUT.
        store.scheduleMarkChannelRead(channelID: "root", messageID: "m4", seq: 4)
        store.scheduleMarkChannelRead(channelID: "root", messageID: "m5", seq: 5)
        try await Task.sleep(for: .milliseconds(80))

        let putRequests = ReadReceiptsMockURLProtocol.requests().filter { $0.method == "PUT" && $0.path == "/api/v1/channels/root/read-cursor" }
        #expect(putRequests.count == 1)
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Disconnect clears all read-receipt caches.
        await store.disconnectFromServer()
        #expect(store.channelReadCursorsByChannel.isEmpty)
        #expect(store.directReadCursorsByPeer.isEmpty)
        #expect(store.directPeerReceiptsByPeer.isEmpty)
    }

    @Test("leaveChannel drops SSE bearer token immediately via setActiveJoinToken(nil)")
    @MainActor
    func leaveChannelDropsSSEBearerToken() async throws {
        defer { ReadReceiptsMockURLProtocol.reset() }
        ReadReceiptsMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                json = #"{"server_id":"srv-1","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[]}"#
            case ("POST", "/api/v1/channels/root/token"):
                json = #"{"url":"ws://localhost:7880","token":"jwt-voice","channel_id":"root","room_name":"mumbo-root","identity":"me","display_name":"Me","expires_at":"2026-12-27T00:00:00Z"}"#
            default:
                json = #"{}"#
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
        }

        final class TokenBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String?] = []
            func append(_ value: String?) { lock.withLock { items.append(value) } }
            func snapshot() -> [String?] { lock.withLock { items } }
        }
        let tokens = TokenBox()
        let suite = "ReadReceiptsSyncTests.leave.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, bearerToken in
                tokens.append(bearerToken)
                return AsyncThrowingStream { _ in }
            },
            apiClientFactory: { makeMockAPIClient(baseURL: $0) }
        )
        let bookmark = MumboServerBookmark(name: "Demo", baseURLString: "https://mumbo.example.test", identity: "me", displayName: "Me")
        await store.connect(to: bookmark, autoJoinRoot: true)
        let sawVoiceToken = await waitUntil { tokens.snapshot().contains("jwt-voice") }
        #expect(sawVoiceToken)

        await store.leaveChannel()
        let droppedToken = await waitUntil { tokens.snapshot().last == Optional<String>.none }
        #expect(droppedToken)
    }

    @Test("Stale late loadChannelHistory and loadDirectMessages are dropped across server switch")
    @MainActor
    func lateHistoryResponsesDroppedAcrossServerSwitch() async throws {
        defer { ReadReceiptsMockURLProtocol.reset() }
        final class DeferredQueue: @unchecked Sendable {
            private let lock = NSLock()
            private var gates: [DispatchSemaphore] = []
            func enqueue() -> DispatchSemaphore {
                let s = DispatchSemaphore(value: 0)
                lock.withLock { gates.append(s) }
                return s
            }
            func releaseAll() {
                let all = lock.withLock { let copy = gates; gates.removeAll(); return copy }
                all.forEach { $0.signal() }
            }
        }
        let deferred = DeferredQueue()

        // Use dedicated ephemeral URLSession per client so stalled s1 requests never block s2.
        let s1Config = URLSessionConfiguration.ephemeral
        s1Config.protocolClasses = [ReadReceiptsMockURLProtocol.self]
        let s2Config = URLSessionConfiguration.ephemeral
        s2Config.protocolClasses = [ReadReceiptsMockURLProtocol.self]
        let s1Session = URLSession(configuration: s1Config)
        let s2Session = URLSession(configuration: s2Config)

        ReadReceiptsMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                let sid = url.host?.contains("two") == true ? "srv-2" : "srv-1"
                json = #"{"server_id":"\#(sid)","name":"S","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[]}"#
            case ("GET", "/api/v1/channels/root/messages"):
                let gate = deferred.enqueue()
                _ = gate.wait(timeout: .now() + 2)
                json = #"{"messages":[{"id":"stale-1","seq":1,"client_msg_id":"11111111-1111-4111-8111-111111111111","scope":"channel","channel_id":"root","sender_identity":"mallory","body":"stale-from-s1","format":"plain","created_at":"2026-12-26T00:00:00Z"}],"has_more":false,"read_cursor":{"identity":"me","channel_id":"root","last_read_message_id":"stale-1","last_read_seq":1,"unread_count":7,"updated_at":"2026-12-26T00:00:00Z"}}"#
            case ("GET", "/api/v1/direct-messages/alice"):
                let gate = deferred.enqueue()
                _ = gate.wait(timeout: .now() + 2)
                json = #"{"messages":[{"id":"dm-stale","seq":1,"client_msg_id":"22222222-2222-4222-8222-222222222222","scope":"direct","sender_identity":"alice","recipient_identity":"me","body":"dm-from-s1","format":"plain","created_at":"2026-12-26T00:00:00Z"}],"has_more":false,"self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-stale","last_read_seq":1,"unread_count":5},"peer_cursor":{"identity":"alice","last_read_message_id":"dm-stale","last_read_seq":1}}"#
            default:
                json = #"{}"#
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
        }

        let suite = "ReadReceiptsSyncTests.switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, _ in AsyncThrowingStream { _ in } },
            apiClientFactory: { baseURL in
                let session = baseURL.host?.contains("two") == true ? s2Session : s1Session
                return MumboAPIClient(baseURL: baseURL, session: session)
            }
        )

        let s1 = MumboServerBookmark(name: "S1", baseURLString: "https://one.example.test", identity: "me", displayName: "Me")
        let s2 = MumboServerBookmark(name: "S2", baseURLString: "https://two.example.test", identity: "me", displayName: "Me")
        await store.connect(to: s1, autoJoinRoot: false)
        store.setActiveJoinToken("tok-s1")

        let staleChannelTask = Task { await store.loadChannelHistory(channelID: "root") }
        let staleDMTask = Task { await store.loadDirectMessages(peerIdentity: "alice") }
        try await Task.sleep(for: .milliseconds(30))

        await store.connect(to: s2, autoJoinRoot: false)
        store.setActiveJoinToken("tok-s2")
        // Verify defer from stale s1 task does not clear s2's loading flag for the same channelID.
        deferred.releaseAll()

        let chOK = await staleChannelTask.value
        let dmOK = await staleDMTask.value
        #expect(!chOK)
        #expect(!dmOK)
        #expect(store.chatMessages(for: "root").isEmpty)
        #expect(store.unreadCount(forChannel: "root") == 0)
        #expect(store.directPeerReceipt(for: "alice") == nil)
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
    }

    @Test("Stale cursors never overwrite unread counts and read_cursor_updated blocks stale refresh")
    @MainActor
    func staleCursorsAndRefreshGuard() async throws {
        defer { ReadReceiptsMockURLProtocol.reset() }
        let releaseRefresh = DispatchSemaphore(value: 0)
        final class RefreshGate: @unchecked Sendable {
            private let lock = NSLock()
            var channelCalls = 0
            func next() -> Int { lock.withLock { channelCalls += 1; return channelCalls } }
        }
        let gate = RefreshGate()

        ReadReceiptsMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                json = #"{"server_id":"srv-g","name":"G","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
            case ("GET", "/api/v1/channels"):
                let n = gate.next()
                if n == 2 {
                    _ = releaseRefresh.wait(timeout: .now() + 2)
                }
                let unread = n == 1 ? 0 : 9
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z","unread_count":\#(unread),"last_read_message_id":"m5"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[]}"#
            case ("GET", "/api/v1/channels/root/messages"):
                // Return stale cursor m2 (seq 2) with unread_count 8 after newer cursor m5 (seq 5) is already stored.
                json = #"{"messages":[],"has_more":false,"read_cursor":{"identity":"me","channel_id":"root","last_read_message_id":"m2","last_read_seq":2,"unread_count":8,"updated_at":"2026-12-26T00:00:00Z"}}"#
            case ("GET", "/api/v1/direct-messages/alice"):
                let before = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "before" })?.value
                if before == nil {
                    json = #"{"messages":[],"has_more":true,"next_cursor":"c1","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-5","last_read_seq":5,"unread_count":0}}"#
                } else {
                    json = #"{"messages":[],"has_more":false,"self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-2","last_read_seq":2,"unread_count":6}}"#
                }
            default:
                json = #"{}"#
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
        }

        final class StreamBox: @unchecked Sendable {
            private let lock = NSLock()
            var cont: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
            func set(_ c: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) { lock.withLock { cont = c } }
            func get() -> AsyncThrowingStream<MumboServerEvent, Error>.Continuation? { lock.withLock { cont } }
        }
        let streamBox = StreamBox()
        let suite = "ReadReceiptsSyncTests.stale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, _ in
                AsyncThrowingStream { c in streamBox.set(c) }
            },
            apiClientFactory: { makeMockAPIClient(baseURL: $0) }
        )

        let bookmark = MumboServerBookmark(name: "G", baseURLString: "https://g.example.test", identity: "me", displayName: "Me")
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.setActiveJoinToken("tok-g")
        try await Task.sleep(for: .milliseconds(30))

        // Start a refresh that will return stale unread_count = 9.
        let refreshTask = Task { await store.refreshChannelsAndPresence() }
        try await Task.sleep(for: .milliseconds(30))

        // Emit a fresher read_cursor_updated SSE event (seq 5) while refresh is in flight.
        streamBox.get()?.yield(
            MumboServerEvent(
                id: 1,
                timestamp: "2026-12-26T00:05:00Z",
                type: "read_cursor_updated",
                channelID: "root",
                identity: "me",
                readCursor: MumboReadCursorEventPayload(
                    scope: "channel",
                    identity: "me",
                    channelID: "root",
                    lastReadMessageID: "m5",
                    lastReadSeq: 5,
                    updatedAt: "2026-12-26T00:05:00Z"
                )
            )
        )
        try await Task.sleep(for: .milliseconds(30))
        releaseRefresh.signal()
        await refreshTask.value
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Stale loadChannelHistory cursor (m2) must NOT overwrite unread count.
        let histOK = await store.loadChannelHistory(channelID: "root")
        #expect(histOK)
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Stale DM cursor (dm-2, unread 6) must NOT overwrite newer dm-5 (unread 0).
        _ = await store.loadDirectMessages(peerIdentity: "alice", loadMore: false)
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
        _ = await store.loadDirectMessages(peerIdentity: "alice", loadMore: true)
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
    }
}
