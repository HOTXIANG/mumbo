import Foundation
@testable import MumboCore
import XCTest

final class DirectMessagesInboxTests: XCTestCase {
    private actor CapturedRequests {
        var requests: [URLRequest] = []
        func append(_ request: URLRequest) { requests.append(request) }
        func snapshot() -> [URLRequest] { requests }
    }

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        static let lock = NSLock()
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.lock.lock()
            let handler = Self.handler
            Self.lock.unlock()
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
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

    override func tearDown() {
        StubURLProtocol.lock.lock()
        StubURLProtocol.handler = nil
        StubURLProtocol.lock.unlock()
        super.tearDown()
    }

    private let baseURL = URL(string: "http://127.0.0.1:8080")!

    private func makeHTTPResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store"
            ]
        )!
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeClient() -> MumboAPIClient {
        MumboAPIClient(baseURL: baseURL, session: makeSession())
    }

    @MainActor
    private func makeStore(
        authenticatedEventStreamFactory: (@Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error>)? = nil
    ) -> (MumboSessionStore, String) {
        let suite = "mumbo.tests.dm.inbox.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let client = makeClient()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs,
            authenticatedEventStreamFactory: authenticatedEventStreamFactory,
            apiClientFactory: { _ in client }
        )
        return (store, suite)
    }

    @MainActor
    private func connectAndJoin(
        store: MumboSessionStore,
        identity: String = "alice",
        displayName: String = "Alice"
    ) async {
        let existingHandler = StubURLProtocol.lock.withLock { StubURLProtocol.handler }
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = { req in
                let path = req.url?.path ?? ""
                if path.hasSuffix("/api/v1/server") {
                    let json = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if path.hasSuffix("/api/v1/channels") {
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"room-root","created_at":"2026-12-26T00:00:00Z"},{"id":"design","parent_id":"root","name":"Design","description":"","position":1,"max_users":0,"room_name":"room-design","created_at":"2026-12-26T00:00:00Z"}]}"#.utf8))
                }
                if path.hasSuffix("/api/v1/presence") {
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"participants":[]}"#.utf8))
                }
                if path.hasSuffix("/api/v1/channels/root/token") {
                    let json = """
                    {"url":"ws://127.0.0.1:7880","token":"jwt-test-token","channel_id":"root","room_name":"room-root","identity":"\(identity)","display_name":"\(displayName)","expires_at":"2026-12-27T01:00:00Z"}
                    """
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if let existingHandler {
                    return try existingHandler(req)
                }
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"conversations":[]}"#.utf8))
            }
        }

        let bookmark = MumboServerBookmark(
            name: "Local",
            baseURLString: baseURL.absoluteString,
            identity: identity,
            displayName: displayName
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertTrue(store.isConnectedToServer)
    }

    // MARK: - 1. Codable Round-Trip

    func testDirectConversationCodableRoundTrip() throws {
        let json = """
        {
          "conversations": [
            {
              "peer_identity": "maya",
              "peer_display_name": "Maya Chen",
              "peer_has_avatar": true,
              "peer_avatar_etag": "\\"abc123\\"",
              "last_message_id": "dm-42",
              "last_message_seq": 42,
              "last_message_preview": "Sound check ready!",
              "last_message_sender_identity": "maya",
              "last_message_at": "2026-12-26T01:30:00Z",
              "unread_count": 3
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(DirectConversationListResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.conversations.count, 1)
        let conv = decoded.conversations[0]
        XCTAssertEqual(conv.id, "maya")
        XCTAssertEqual(conv.peerIdentity, "maya")
        XCTAssertEqual(conv.peerDisplayName, "Maya Chen")
        XCTAssertEqual(conv.peerHasAvatar, true)
        XCTAssertEqual(conv.peerAvatarETag, "\"abc123\"")
        XCTAssertEqual(conv.lastMessageID, "dm-42")
        XCTAssertEqual(conv.lastMessageSeq, 42)
        XCTAssertEqual(conv.lastMessagePreview, "Sound check ready!")
        XCTAssertEqual(conv.lastMessageSenderIdentity, "maya")
        XCTAssertEqual(conv.unreadCount, 3)

        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(DirectConversationListResponse.self, from: reencoded)
        XCTAssertEqual(roundTripped, decoded)
    }

    // MARK: - 2. Policy Guards

    func testDirectMessagePolicyFailClosedAndPublicEventIDGuard() {
        let validIncoming = MumboMessage(
            id: "dm-1",
            seq: 1,
            clientMsgID: "c-1",
            scope: .direct,
            senderIdentity: "maya",
            senderDisplayName: "Maya",
            recipientIdentity: "alice",
            body: "hi",
            format: .plain,
            createdAt: "2026-12-26T01:00:00Z"
        )
        XCTAssertTrue(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(validIncoming, localIdentity: "alice"))
        XCTAssertTrue(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(validIncoming, localIdentity: "maya"))
        XCTAssertEqual(MumboDirectMessagePolicy.peerIdentity(for: validIncoming, localIdentity: "alice"), "maya")
        XCTAssertEqual(MumboDirectMessagePolicy.peerIdentity(for: validIncoming, localIdentity: "maya"), "alice")

        // Third party must fail closed.
        XCTAssertFalse(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(validIncoming, localIdentity: "mallory"))
        XCTAssertNil(MumboDirectMessagePolicy.peerIdentity(for: validIncoming, localIdentity: "mallory"))

        // Missing or empty local identity must fail closed.
        XCTAssertFalse(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(validIncoming, localIdentity: nil))
        XCTAssertFalse(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(validIncoming, localIdentity: "  "))

        // Non-direct scope must fail closed.
        let channelMsg = MumboMessage(
            id: "ch-1",
            seq: 2,
            clientMsgID: "c-2",
            scope: .channel,
            channelID: "root",
            senderIdentity: "maya",
            senderDisplayName: "Maya",
            recipientIdentity: "alice",
            body: "public",
            format: .plain,
            createdAt: "2026-12-26T01:00:00Z"
        )
        XCTAssertFalse(MumboDirectMessagePolicy.isAuthorizedDirectMessageEvent(channelMsg, localIdentity: "alice"))

        // Private SSE event with id=0 or nil must NOT advance public Last-Event-ID.
        let dmEventZero = MumboServerEvent(id: 0, type: "direct_message_created", message: validIncoming)
        let dmEventNil = MumboServerEvent(id: nil, type: "direct_message_created", message: validIncoming)
        let dmEventNonZero = MumboServerEvent(id: 99, type: "direct_message_created", message: validIncoming)
        let publicEvent = MumboServerEvent(id: 12, type: "message_created", channelID: "root")
        XCTAssertFalse(MumboDirectMessagePolicy.shouldAdvancePublicEventID(dmEventZero))
        XCTAssertFalse(MumboDirectMessagePolicy.shouldAdvancePublicEventID(dmEventNil))
        XCTAssertFalse(MumboDirectMessagePolicy.shouldAdvancePublicEventID(dmEventNonZero))
        XCTAssertTrue(MumboDirectMessagePolicy.shouldAdvancePublicEventID(publicEvent))

        // Attachment-only preview falls back to [Image].
        XCTAssertEqual(MumboDirectMessagePolicy.formatPreview(body: "   \n ", attachmentCount: 2), "[Image]")
        XCTAssertEqual(MumboDirectMessagePolicy.formatPreview(body: "  hello\n  world  ", attachmentCount: 0), "hello world")
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 120), "99+")
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 7), "7")
    }

    // MARK: - 3. API Route, Auth & No-Store Cache Policy

    func testAPIClientDirectEndpointsUseCanonicalRouteAndNoStore() async throws {
        let captured = CapturedRequests()
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = { req in
                Task { await captured.append(req) }
                let path = req.url?.path ?? ""
                if path == "/api/v1/direct-messages" {
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"conversations":[]}"#.utf8))
                }
                if path == "/api/v1/direct-messages/maya", req.httpMethod == "GET" {
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"messages":[],"has_more":false}"#.utf8))
                }
                if path == "/api/v1/direct-messages/maya", req.httpMethod == "POST" {
                    let json = #"{"message":{"id":"dm-9","seq":9,"client_msg_id":"cid-9","scope":"direct","sender_identity":"alice","sender_display_name":"Alice","recipient_identity":"maya","body":"hello","format":"plain","created_at":"2026-12-26T02:00:00Z"},"deduplicated":false}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 201), Data(json.utf8))
                }
                return (self.makeHTTPResponse(url: req.url!, status: 404), Data("{}".utf8))
            }
        }

        let client = makeClient()
        _ = try await client.listDirectConversations(limit: 25, bearerToken: "jwt-secret-123")
        _ = try await client.listDirectMessages(peerIdentity: "maya", limit: 20, bearerToken: "jwt-secret-123")
        _ = try await client.sendDirectMessage(
            peerIdentity: "maya",
            request: CreateMessageRequest(
                clientMsgID: "cid-9",
                senderIdentity: "alice",
                senderDisplayName: "Alice",
                body: "hello",
                format: .plain
            ),
            bearerToken: "jwt-secret-123"
        )

        let requests = await captured.snapshot()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].url?.path, "/api/v1/direct-messages")
        XCTAssertEqual(requests[0].url?.query, "limit=25")
        for req in requests {
            XCTAssertFalse(req.url?.path.contains("/api/v1/dm/") ?? false)
            XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-secret-123")
            XCTAssertFalse(req.url?.query?.contains("jwt-secret-123") ?? false)
        }
    }

    // MARK: - 4. Real-Time SSE, Unread Sync, Ignore & Notification Gating, Timeline Separation

    @MainActor
    func testPrivateSSEUpdatesInboxIgnoresUnauthorizedAndSeparatesTimelines() async {
        final class StreamBox: @unchecked Sendable {
            let lock = NSLock()
            var continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
            var pending: [MumboServerEvent] = []
            func set(_ c: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) {
                let queued: [MumboServerEvent] = lock.withLock {
                    continuation = c
                    let copy = pending
                    pending.removeAll()
                    return copy
                }
                for event in queued {
                    c.yield(event)
                }
            }
            func yield(_ e: MumboServerEvent) {
                let c: AsyncThrowingStream<MumboServerEvent, Error>.Continuation? = lock.withLock {
                    if let continuation { return continuation }
                    pending.append(e)
                    return nil
                }
                c?.yield(e)
            }
            func finish() {
                let c = lock.withLock {
                    let existing = continuation
                    continuation = nil
                    return existing
                }
                c?.finish()
            }
        }
        let streamBox = StreamBox()
        let (store, suite) = makeStore { _, _, _ in
            AsyncThrowingStream { continuation in
                streamBox.set(continuation)
            }
        }
        defer {
            streamBox.finish()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice")
        // Wait for post-join background inbox refresh (`{"conversations":[]}`) to finish before
        // simulating subsequent live SSE frames so the mock static empty response does not race after dm-1.
        try? await Task.sleep(nanoseconds: 120_000_000)
        store.preferences.notificationsEnabled = true
        store.preferences.notificationPreferences.directMessage = true
        store.setFocusedChannel("root")
        store.setParticipantIgnored(id: "troll", ignored: true)

        var notifiedPeers: [String] = []
        store.onDirectMessageNotification = { _, peer in
            notifiedPeers.append(peer)
        }

        let secretBody = "super-private-dm-payload-9f8e7d"
        streamBox.yield(MumboServerEvent(
            id: 50,
            type: "message_created",
            channelID: "root",
            message: MumboMessage(
                id: "pub-1",
                seq: 1,
                clientMsgID: "pub-c-1",
                scope: .channel,
                channelID: "root",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "channel hello",
                format: .plain,
                createdAt: "2026-12-26T02:00:00Z"
            )
        ))

        // Authorized private DM with id=0 (must NOT clobber lastEventID)
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: MumboMessage(
                id: "dm-1",
                seq: 1,
                clientMsgID: "dm-c-1",
                scope: .direct,
                senderIdentity: "maya",
                senderDisplayName: "Maya",
                recipientIdentity: "alice",
                body: secretBody,
                format: .plain,
                createdAt: "2026-12-26T02:01:00Z"
            )
        ))

        // Unauthorized third-party DM (must be silently dropped)
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: MumboMessage(
                id: "dm-leak",
                seq: 2,
                clientMsgID: "dm-c-leak",
                scope: .direct,
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                recipientIdentity: "charlie",
                body: "leak-secret",
                format: .plain,
                createdAt: "2026-12-26T02:02:00Z"
            )
        ))

        // Ignored sender DM (must suppress unread & notification)
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: MumboMessage(
                id: "dm-troll",
                seq: 3,
                clientMsgID: "dm-c-troll",
                scope: .direct,
                senderIdentity: "troll",
                senderDisplayName: "Troll",
                recipientIdentity: "alice",
                body: "ignored-spam",
                format: .plain,
                createdAt: "2026-12-26T02:03:00Z"
            )
        ))

        try? await Task.sleep(nanoseconds: 200_000_000)

        // Timeline separation: public channel contains ONLY public message.
        XCTAssertEqual(store.timelineMessages(for: "root").map(\.body), ["channel hello"])
        // Dedicated DM thread contains Maya's DM only.
        XCTAssertEqual(store.directMessages(for: "maya").map(\.body), [secretBody])
        XCTAssertTrue(store.directMessages(for: "bob").isEmpty)
        XCTAssertTrue(store.directMessages(for: "charlie").isEmpty)
        XCTAssertTrue(store.directMessages(for: "troll").isEmpty)

        // Conversation inbox & unread count updated.
        XCTAssertEqual(store.directConversations.count, 1)
        XCTAssertEqual(store.directConversations.first?.peerIdentity, "maya")
        XCTAssertEqual(store.directConversations.first?.unreadCount, 1)
        XCTAssertEqual(store.directUnreadCountsByPeer["maya"], 1)
        XCTAssertEqual(notifiedPeers, ["maya"])

        // Focusing DM clears unread in tracker AND conversation summary.
        store.setFocusedDirectPeer("maya")
        XCTAssertEqual(store.directUnreadCountsByPeer["maya"] ?? 0, 0)
        XCTAssertEqual(store.directConversations.first?.unreadCount, 0)

        // Notification preference gating: disable directMessage -> no callback on next DM.
        store.preferences.notificationPreferences.directMessage = false
        store.setFocusedDirectPeer(nil)
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: MumboMessage(
                id: "dm-2",
                seq: 4,
                clientMsgID: "dm-c-2",
                scope: .direct,
                senderIdentity: "maya",
                senderDisplayName: "Maya",
                recipientIdentity: "alice",
                body: "second private msg",
                format: .plain,
                createdAt: "2026-12-26T02:04:00Z"
            )
        ))
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(notifiedPeers, ["maya"])
        XCTAssertEqual(store.directConversations.first?.unreadCount, 1)
        XCTAssertEqual(store.directConversations.first?.lastMessagePreview, "second private msg")

        // Verify zero DM body or peer leakage in diagnostics log.
        let diagDump = MumboDiagnosticsLogBuffer.shared.entries().map { $0.message }.joined(separator: "\n")
        XCTAssertFalse(diagDump.contains(secretBody))
        XCTAssertFalse(diagDump.contains("second private msg"))
        XCTAssertFalse(diagDump.contains("leak-secret"))
    }
}
