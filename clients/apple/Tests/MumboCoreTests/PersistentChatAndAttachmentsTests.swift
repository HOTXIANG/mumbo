import Foundation
import XCTest
@testable import MumboCore

private final class Issue325MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = Self.readBody(from: request)
        do {
            let (response, data) = try handler(request, body)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let httpBody = request.httpBody {
            return httpBody
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@MainActor
final class PersistentChatAndAttachmentsTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:8090")!

    override func tearDown() {
        Issue325MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeMockClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Issue325MockURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func makeStore() -> (MumboSessionStore, String) {
        let suite = "mumbo.test.issue325.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let client = makeMockClient()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            preferences: prefs,
            apiClientFactory: { _ in client }
        )
        return (store, suite)
    }

    private func httpResponse(url: URL, status: Int, headers: [String: String] = ["Content-Type": "application/json"]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private func connectAndJoin(store: MumboSessionStore, token: String = "secret-jwt-value-xyz") async {
        Issue325MockURLProtocol.handler = { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/api/v1/server") {
                let json = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let json = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z"},{"id":"lobby","parent_id":"root","name":"Lobby","description":"","position":1,"max_users":0,"room_name":"mumbo-lobby","created_at":"2026-12-25T00:00:00Z"}]}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                let json = #"{"participants":[{"identity":"alice","display_name":"Alice","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-25T00:00:00Z"}]}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels/root/token") {
                let json = """
                {"url":"ws://localhost:7880","token":"\(token)","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T01:00:00Z"}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/events") {
                return (self.httpResponse(url: req.url!, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 200), Data("{}".utf8))
        }
        let bookmark = MumboServerBookmark(name: "Test", baseURLString: baseURL.absoluteString, identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: true)
    }

    // MARK: - Cursor-paginated history & client_msg_id deduplication

    func testLoadsCursorPaginatedHistoryChronologicallyAndDeduplicates() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        await connectAndJoin(store: store)

        let sharedClientID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        var requestedBefore: [String?] = []

        Issue325MockURLProtocol.handler = { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/channels") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"channels":[]}"#.utf8))
            }
            if path.hasSuffix("/presence") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasSuffix("/live") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"channel_id":"root","room_name":"mumbo-root","e2ee_enabled":false,"whip_available":false,"max_concurrent_streams":2,"active_count":0,"streams":[]}"#.utf8))
            }
            if path.hasSuffix("/read-cursors") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"channel_id":"root","read_cursors":[],"total_readers":0}"#.utf8))
            }
            if path.hasSuffix("/direct-messages") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"conversations":[]}"#.utf8))
            }
            if path.hasSuffix("/events") {
                return (self.httpResponse(url: req.url!, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            let components = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
            let before = components?.queryItems?.first(where: { $0.name == "before" })?.value
            requestedBefore.append(before)

            if before == nil {
                // Page 1 (newest first): msg-3, msg-2
                let json = """
                {"messages":[
                  {"id":"msg-3","seq":3,"client_msg_id":"33333333-3333-4333-8333-333333333333","scope":"channel","channel_id":"root","sender_identity":"bob","sender_display_name":"Bob","body":"third","format":"plain","created_at":"2026-12-25T00:03:00Z"},
                  {"id":"msg-2","seq":2,"client_msg_id":"\(sharedClientID)","scope":"channel","channel_id":"root","sender_identity":"bob","sender_display_name":"Bob","body":"second","format":"plain","created_at":"2026-12-25T00:02:00Z"}
                ],"next_cursor":"msg-2","has_more":true}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            } else {
                // Page 2 (older): msg-1
                let json = """
                {"messages":[
                  {"id":"msg-1","seq":1,"client_msg_id":"11111111-1111-4111-8111-111111111111","scope":"channel","channel_id":"root","sender_identity":"bob","sender_display_name":"Bob","body":"first","format":"plain","created_at":"2026-12-25T00:01:00Z"}
                ],"has_more":false}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
        }

        // Load first page
        let ok1 = await store.loadChannelHistory(channelID: "root", loadMore: false, limit: 2)
        XCTAssertTrue(ok1)
        XCTAssertEqual(store.chatMessages(for: "root").map(\.body), ["second", "third"])
        XCTAssertEqual(store.chatHistoryHasMoreByChannel["root"], true)
        XCTAssertEqual(store.chatHistoryCursorByChannel["root"], "msg-2")

        // Load older page via cursor
        let ok2 = await store.loadChannelHistory(channelID: "root", loadMore: true, limit: 2)
        XCTAssertTrue(ok2)
        XCTAssertEqual(requestedBefore, [nil, "msg-2"])
        XCTAssertEqual(store.chatMessages(for: "root").map(\.body), ["first", "second", "third"])
        XCTAssertEqual(store.chatHistoryHasMoreByChannel["root"], false)

        // Injecting duplicate client_msg_id via Text Stream must NOT duplicate.
        let duplicateLive = MumboTextMessage(
            id: UUID(uuidString: sharedClientID)!,
            topic: MumboRealtimeTopics.textChat,
            senderID: "bob",
            senderName: "Bob",
            channelID: "root",
            body: "second"
        )
        store.voiceTransport.onTextStreamReceived?(duplicateLive)
        XCTAssertEqual(store.chatMessages(for: "root").map(\.body), ["first", "second", "third"])
        XCTAssertTrue(store.hasSeenClientMsgID(sharedClientID, in: "root"))
    }

    // MARK: - Optimistic send, Not sent marker, and idempotent retry

    func testOptimisticSendFailureMarksNotSentAndRetryReusesClientMsgID() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        await connectAndJoin(store: store)

        var capturedClientMsgIDs: [String] = []
        var shouldFail = true

        Issue325MockURLProtocol.handler = { req, body in
            if req.httpMethod == "POST", req.url?.path.hasSuffix("/api/v1/channels/root/messages") == true {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let clientID = (obj?["client_msg_id"] as? String) ?? ""
                capturedClientMsgIDs.append(clientID)

                if shouldFail {
                    return (self.httpResponse(url: req.url!, status: 500), Data(#"{"error":{"code":"internal_error","message":"boom"}}"#.utf8))
                }
                let json = """
                {"message":{"id":"msg-99","seq":99,"client_msg_id":"\(clientID)","scope":"channel","channel_id":"root","sender_identity":"alice","sender_display_name":"Alice","body":"hello retry","format":"plain","created_at":"2026-12-25T00:10:00Z"},"deduplicated":false}
                """
                return (self.httpResponse(url: req.url!, status: 201), Data(json.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 200), Data("{}".utf8))
        }

        let firstAttempt = await store.sendChatMessage("hello retry", channelID: "root")
        XCTAssertFalse(firstAttempt)
        XCTAssertEqual(store.chatMessages(for: "root").count, 1)
        let failed = try XCTUnwrap(store.chatMessages(for: "root").first)
        XCTAssertEqual(failed.deliveryState, .failed)
        XCTAssertEqual(failed.failureReason, "Not sent")

        // Retry with server healthy — must reuse exact same client_msg_id!
        shouldFail = false
        let retried = await store.retryChatMessage(clientMsgID: failed.clientMsgID, in: "root")
        XCTAssertTrue(retried)
        XCTAssertEqual(capturedClientMsgIDs.count, 2)
        XCTAssertEqual(capturedClientMsgIDs[0], capturedClientMsgIDs[1])
        XCTAssertEqual(store.chatMessages(for: "root").count, 1)
        let sent = try XCTUnwrap(store.chatMessages(for: "root").first)
        XCTAssertEqual(sent.deliveryState, .sent)
        XCTAssertEqual(sent.serverMessageID, "msg-99")
    }

    // MARK: - Cross-channel PMs without self-echo duplication

    func testDirectMessagesDeduplicateSelfEchoAndRenderPMKind() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        await connectAndJoin(store: store)

        Issue325MockURLProtocol.handler = { req, body in
            if req.httpMethod == "POST", req.url?.path.hasSuffix("/api/v1/direct-messages/bob") == true {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let clientID = (obj?["client_msg_id"] as? String) ?? ""
                let json = """
                {"message":{"id":"pm-1","seq":10,"client_msg_id":"\(clientID)","scope":"direct","sender_identity":"alice","sender_display_name":"Alice","recipient_identity":"bob","body":"secret hi","format":"plain","created_at":"2026-12-25T00:11:00Z"},"deduplicated":false}
                """
                return (self.httpResponse(url: req.url!, status: 201), Data(json.utf8))
            }
            if req.httpMethod == "GET", req.url?.path.hasSuffix("/api/v1/direct-messages/bob") == true {
                let sent = store.directMessages(for: "bob").first!
                let json = """
                {"messages":[
                  {"id":"pm-1","seq":10,"client_msg_id":"\(sent.clientMsgID)","scope":"direct","sender_identity":"alice","sender_display_name":"Alice","recipient_identity":"bob","body":"secret hi","format":"plain","created_at":"2026-12-25T00:11:00Z"},
                  {"id":"pm-2","seq":11,"client_msg_id":"99999999-9999-4999-8999-999999999999","scope":"direct","sender_identity":"bob","sender_display_name":"Bob","recipient_identity":"alice","body":"hey back","format":"plain","created_at":"2026-12-25T00:12:00Z"}
                ],"has_more":false}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 200), Data("{}".utf8))
        }

        let sent = await store.sendDirectMessage(to: "bob", displayName: "Bob", body: "secret hi")
        XCTAssertTrue(sent)
        XCTAssertEqual(store.directMessages(for: "bob").count, 1)
        XCTAssertEqual(store.directMessages(for: "bob").first?.kind, .directMessage)
        XCTAssertEqual(store.directMessages(for: "bob").first?.deliveryState, .sent)

        // Fetching history containing self-echo must NOT duplicate pm-1.
        _ = await store.loadDirectMessages(peerIdentity: "bob")
        let pms = store.directMessages(for: "bob")
        XCTAssertEqual(pms.count, 2)
        XCTAssertEqual(pms.map(\.body), ["secret hi", "hey back"])
        // #572 timeline separation: direct messages never leak into public channel timelines.
        XCTAssertEqual(store.timelineMessages(for: "root").filter { $0.kind == .directMessage }.count, 0)
    }

    // MARK: - Ignored users filtering & unread state

    func testIgnoredUsersFilteredAndUnreadBadgesTrackFocus() async {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        await connectAndJoin(store: store)

        store.setFocusedChannel("root")
        store.setParticipantIgnored(id: "troll", ignored: true)
        XCTAssertTrue(store.isParticipantIgnored("troll"))

        // Unfocused channel message from normal user increments unread count.
        let bobMsg = MumboChatMessage(senderID: "bob", senderName: "Bob", channelID: "lobby", body: "hello lobby")
        store.voiceTransport.onChatMessageReceived?(bobMsg)
        XCTAssertEqual(store.unreadCount(forChannel: "lobby"), 1)

        // Message from ignored user is hidden and does NOT bump unread.
        let trollMsg = MumboChatMessage(senderID: "troll", senderName: "Troll", channelID: "lobby", body: "spam")
        store.voiceTransport.onChatMessageReceived?(trollMsg)
        XCTAssertEqual(store.unreadCount(forChannel: "lobby"), 1)
        XCTAssertEqual(store.chatMessages(for: "lobby").map(\.body), ["hello lobby"])

        // Own message does NOT bump unread.
        let selfMsg = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "lobby", body: "my note")
        store.voiceTransport.onChatMessageReceived?(selfMsg)
        XCTAssertEqual(store.unreadCount(forChannel: "lobby"), 1)

        // Focusing channel clears unread count immediately.
        store.setFocusedChannel("lobby")
        XCTAssertEqual(store.unreadCount(forChannel: "lobby"), 0)

        // Disconnect clears unread state and join token.
        await store.disconnectFromServer()
        XCTAssertEqual(store.totalUnreadCount, 0)
        XCTAssertTrue(store.directMessagesByPeer.isEmpty)
        XCTAssertTrue(store.attachmentsByID.isEmpty)
    }

    // MARK: - System events & adjacent dedupe

    func testSystemEventSynthesisAndAdjacentDedupe() {
        let root = MumboChannel(id: "root", parentID: nil, name: "Root", roomName: "mumbo-root", createdAt: "2026-12-25T00:00:00Z")
        let lobby = MumboChannel(id: "lobby", parentID: "root", name: "Lobby", roomName: "mumbo-lobby", createdAt: "2026-12-25T00:00:00Z")
        let map = ["root": root, "lobby": lobby]
        let alice = PresenceParticipant(identity: "alice", displayName: "Alice", channelID: "root", roomName: "mumbo-root", joinedAt: "2026-12-25T00:00:00Z")
        let bobRoot = PresenceParticipant(identity: "bob", displayName: "Bob", channelID: "root", roomName: "mumbo-root", joinedAt: "2026-12-25T00:00:00Z")
        let bobLobby = PresenceParticipant(identity: "bob", displayName: "Bob", channelID: "lobby", roomName: "mumbo-lobby", joinedAt: "2026-12-25T00:00:00Z")

        let joined = MumboSystemEventSynthesizer.diff(previous: [alice], next: [alice, bobRoot], channelsByID: map, localIdentity: "alice")
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(joined[0].body, "Bob joined #Root")
        XCTAssertTrue(MumboSystemEventSynthesizer.isAdjacentDuplicate(joined[0], in: joined))

        let moved = MumboSystemEventSynthesizer.diff(previous: [alice, bobRoot], next: [alice, bobLobby], channelsByID: map, localIdentity: "alice")
        XCTAssertEqual(moved.count, 2)
        XCTAssertTrue(moved.contains { $0.channelID == "root" && $0.body.contains("moved to #Lobby") })
        XCTAssertTrue(moved.contains { $0.channelID == "lobby" && $0.body.contains("entered from #Root") })

        let left = MumboSystemEventSynthesizer.diff(previous: [alice, bobLobby], next: [alice], channelsByID: map, localIdentity: "alice")
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(left[0].body, "Bob left #Lobby")
    }

    // MARK: - Restricted Markdown + Safe Auto-Links

    func testRestrictedMarkdownAutoLinksAndXSSSafety() {
        let input = "Visit https://example.com/a(b). And javascript:alert(1) or <script>alert(2)</script> or mumbo://join/123!"
        let blocks = MumboRestrictedMarkdown.parse(input, detectAutoLinks: true)
        guard case let .paragraph(runs) = blocks.first else {
            return XCTFail("Expected single paragraph block")
        }

        let links = runs.compactMap { run -> URL? in
            if case let .link(_, url) = run { return url }
            return nil
        }
        XCTAssertEqual(links.map(\.absoluteString), ["https://example.com/a(b)", "mumbo://join/123"])

        let plainText = runs.compactMap { run -> String? in
            if case let .text(value) = run { return value }
            return nil
        }.joined()
        XCTAssertTrue(plainText.contains("javascript:alert(1)"))
        XCTAssertTrue(plainText.contains("<script>alert(2)</script>"))
        XCTAssertTrue(plainText.contains(". And "))
    }

    // MARK: - Authenticated Attachment Upload/Download & JWT Redaction

    func testAttachmentUploadDownloadETagAndJWTRedaction() async throws {
        let secretJWT = "eyJhbGciOiJIUzI1NiJ9.supersecretpayload.signatureXYZ"
        let client = makeMockClient()
        var sawAuthHeader: String?
        var sawIfNoneMatch: String?

        Issue325MockURLProtocol.handler = { req, body in
            sawAuthHeader = req.value(forHTTPHeaderField: "Authorization")
            sawIfNoneMatch = req.value(forHTTPHeaderField: "If-None-Match")

            if req.httpMethod == "POST", req.url?.path.hasSuffix("/api/v1/attachments") == true {
                let bodyStr = String(decoding: body, as: UTF8.self)
                XCTAssertTrue(bodyStr.contains("name=\"channel_id\""))
                XCTAssertTrue(bodyStr.contains("name=\"file\""))
                let json = """
                {"id":"att-1","mime_type":"image/jpeg","width":640,"height":480,"size_bytes":42,"url":"/api/v1/attachments/att-1","thumb_url":"/api/v1/attachments/att-1?variant=thumb","created_at":"2026-12-25T00:00:00Z"}
                """
                return (self.httpResponse(url: req.url!, status: 201), Data(json.utf8))
            }
            if req.httpMethod == "GET", req.url?.path.hasSuffix("/api/v1/attachments/att-1") == true {
                if req.value(forHTTPHeaderField: "If-None-Match") == "\"etag-1\"" {
                    return (self.httpResponse(url: req.url!, status: 304), Data())
                }
                return (
                    self.httpResponse(
                        url: req.url!,
                        status: 200,
                        headers: ["Content-Type": "image/jpeg", "ETag": "\"etag-1\""]
                    ),
                    Data([0xFF, 0xD8, 0xFF, 0xD9])
                )
            }
            if req.url?.path.hasSuffix("/api/v1/attachments/leak") == true {
                // Simulate a buggy proxy echoing the JWT inside an error body.
                let err = #"{"error":{"code":"unauthorized","message":"bad token \#(secretJWT)"}}"#
                return (self.httpResponse(url: req.url!, status: 401), Data(err.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 404), Data())
        }

        let uploaded = try await client.uploadAttachment(
            data: Data([1, 2, 3]),
            mimeType: "image/jpeg",
            filename: "photo.jpg",
            channelID: "root",
            bearerToken: secretJWT
        )
        XCTAssertEqual(uploaded.id, "att-1")
        XCTAssertEqual(sawAuthHeader, "Bearer \(secretJWT)")

        let dl = try await client.downloadAttachment(id: "att-1", variant: .thumb, bearerToken: secretJWT)
        guard case let .data(bytes, mime, etag) = dl else {
            return XCTFail("Expected .data result")
        }
        XCTAssertEqual(bytes, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(mime, "image/jpeg")
        XCTAssertEqual(etag, "\"etag-1\"")

        let notMod = try await client.downloadAttachment(id: "att-1", variant: .thumb, bearerToken: secretJWT, ifNoneMatch: "\"etag-1\"")
        XCTAssertEqual(notMod, .notModified)
        XCTAssertEqual(sawIfNoneMatch, "\"etag-1\"")

        do {
            _ = try await client.downloadAttachment(id: "leak", variant: .original, bearerToken: secretJWT)
            XCTFail("Expected 401 error")
        } catch let MumboAPIError.httpError(code, _, message) {
            XCTAssertEqual(code, 401)
            XCTAssertFalse(message.contains(secretJWT), "JWT must never leak into error messages")
            XCTAssertTrue(message.contains("[redacted]"))
        }
    }

    // MARK: - Attachment cache & temp preview cleanup

    func testAttachmentCacheTemporaryPreviewCleanup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mumbo-cache-test-\(UUID().uuidString)", isDirectory: true)
        let cache = MumboAttachmentCache(tempDirectory: dir)
        let url = try cache.createTemporaryPreviewFile(id: "att-42", data: Data("preview".utf8), fileExtension: "jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(cache.cachedTemporaryPreviewCount(), 1)

        cache.cleanupTemporaryPreviews()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(cache.cachedTemporaryPreviewCount(), 0)
    }

    // MARK: - Message Grouping

    func testMessageGrouperGroupsConsecutiveSameSenderAndBreaksOnSystemEvent() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let m1 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "a", sentAt: t0)
        let m2 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "b", sentAt: t0.addingTimeInterval(30))
        let sys = MumboChatMessage(senderID: "system", senderName: "System", channelID: "root", body: "Bob joined", kind: .systemEvent, systemEventKey: "join:bob:root", sentAt: t0.addingTimeInterval(40))
        let m3 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "c", sentAt: t0.addingTimeInterval(50))

        let timeline = MumboMessageGrouper.group([m1, m2, sys, m3])
        XCTAssertEqual(timeline.count, 3)
        guard case let .group(g1) = timeline[0],
              case .systemEvent = timeline[1],
              case let .group(g2) = timeline[2] else {
            return XCTFail("Unexpected timeline structure")
        }
        XCTAssertEqual(g1.messages.map(\.body), ["a", "b"])
        XCTAssertEqual(g2.messages.map(\.body), ["c"])
    }

    func testMessageGrouperUses15MinuteStrictWindowAndCalendarDayBoundaries() {
        XCTAssertEqual(MumboMessageGrouper.defaultWindowSeconds, 900)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 0))!

        // 899 s gap stays in one group; exact 900 s and > 900 s gaps split.
        let m1 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "1", sentAt: base)
        let m2 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "2", sentAt: base.addingTimeInterval(899))
        let m3 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "3", sentAt: base.addingTimeInterval(899 + 900))
        let m4 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "4", sentAt: base.addingTimeInterval(899 + 900 + 901))

        let gapTimeline = MumboMessageGrouper.group([m1, m2, m3, m4], calendar: calendar)
        XCTAssertEqual(gapTimeline.count, 3)
        guard case let .group(g1) = gapTimeline[0],
              case let .group(g2) = gapTimeline[1],
              case let .group(g3) = gapTimeline[2] else {
            return XCTFail("Unexpected gap timeline structure")
        }
        XCTAssertEqual(g1.messages.map(\.body), ["1", "2"])
        XCTAssertEqual(g2.messages.map(\.body), ["3"])
        XCTAssertEqual(g3.messages.map(\.body), ["4"])

        // Midnight crossing (23:59 -> 00:01) splits under injected Calendar even at 2 min gap.
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 23, minute: 59))!
        let nextDay = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 0, minute: 1))!
        let nightMsg = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "night", sentAt: lateNight)
        let morningMsg = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "morning", sentAt: nextDay)
        XCTAssertEqual(MumboMessageGrouper.group([nightMsg, morningMsg], calendar: calendar).count, 2)

        // Same UTC instants fall on the same local day in UTC-5 (18:59 -> 19:01) and stay merged.
        var estCalendar = Calendar(identifier: .gregorian)
        estCalendar.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!
        XCTAssertEqual(MumboMessageGrouper.group([nightMsg, morningMsg], calendar: estCalendar).count, 1)

        // Sender, kind (channel vs PM), and recipientID boundaries always split.
        let b1 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "ch", sentAt: base)
        let b2 = MumboChatMessage(senderID: "bob", senderName: "Bob", channelID: "root", body: "bob", sentAt: base.addingTimeInterval(10))
        let b3 = MumboChatMessage(senderID: "bob", senderName: "Bob", recipientID: "alice", recipientName: "Alice", channelID: "root", body: "pm1", kind: .directMessage, sentAt: base.addingTimeInterval(20))
        let b4 = MumboChatMessage(senderID: "bob", senderName: "Bob", recipientID: "carol", recipientName: "Carol", channelID: "root", body: "pm2", kind: .directMessage, sentAt: base.addingTimeInterval(30))
        XCTAssertEqual(MumboMessageGrouper.group([b1, b2, b3, b4], calendar: calendar).count, 4)
    }

    // MARK: - Sticky Sender Header Calculator

    func testStickySenderHeaderCalculatorEdgeCases() {
        typealias Candidate = MumboStickySenderHeaderCalculator.Candidate

        // Empty list returns nil.
        XCTAssertNil(MumboStickySenderHeaderCalculator.resolve(candidates: []))

        // Above/flush with viewport top (minY >= topInset) does not pin.
        XCTAssertNil(
            MumboStickySenderHeaderCalculator.resolve(
                candidates: [
                    Candidate(groupID: "g-above", minY: 12, maxY: 160, headerHeight: 32, hasHeader: true),
                    Candidate(groupID: "g-flush", minY: 0, maxY: 120, headerHeight: 32, hasHeader: true),
                ],
                topInset: 0
            )
        )

        // Scrolled completely past (maxY <= topInset) returns nil.
        XCTAssertNil(
            MumboStickySenderHeaderCalculator.resolve(
                candidates: [
                    Candidate(groupID: "g-past", minY: -200, maxY: 0, headerHeight: 32, hasHeader: true),
                    Candidate(groupID: "g-far-past", minY: -300, maxY: -10, headerHeight: 32, hasHeader: true),
                ],
                topInset: 0
            )
        )

        // Non-header outgoing self groups (hasHeader == false) are excluded.
        XCTAssertNil(
            MumboStickySenderHeaderCalculator.resolve(
                candidates: [
                    Candidate(groupID: "g-self", minY: -40, maxY: 120, headerHeight: 32, hasHeader: false),
                ],
                topInset: 0
            )
        )

        // Actively pinned inside group gives exact 0.0 (never -0.0).
        let active = MumboStickySenderHeaderCalculator.resolve(
            candidates: [
                Candidate(groupID: "g-active", minY: -45, maxY: 120, headerHeight: 32, hasHeader: true),
            ],
            topInset: 10
        )
        XCTAssertEqual(active?.groupID, "g-active")
        XCTAssertEqual(active?.pushOffset, 0.0)
        XCTAssertEqual(active?.roundedPushOffset, 0.0)
        XCTAssertEqual(active?.pushOffset.sign, .plus)
        XCTAssertEqual(active?.roundedPushOffset.sign, .plus)

        // Push-up collision transition (-headerHeight < pushOffset < 0).
        let pushing = MumboStickySenderHeaderCalculator.resolve(
            candidates: [
                Candidate(groupID: "g-push", minY: -100, maxY: 29.74, headerHeight: 32, hasHeader: true),
            ],
            topInset: 10,
            roundingQuantum: 0.5
        )
        XCTAssertEqual(pushing?.groupID, "g-push")
        XCTAssertEqual(pushing?.pushOffset ?? 0, -12.26, accuracy: 0.001)
        XCTAssertEqual(pushing?.roundedPushOffset, -12.5)

        // Rounding near zero normalizes -0.0 to +0.0.
        let nearZero = MumboStickySenderHeaderCalculator.resolve(
            candidates: [
                Candidate(groupID: "g-near-zero", minY: -50, maxY: 31.9, headerHeight: 32, hasHeader: true),
            ],
            topInset: 0,
            roundingQuantum: 0.5
        )
        XCTAssertEqual(nearZero?.roundedPushOffset, 0.0)
        XCTAssertEqual(nearZero?.roundedPushOffset.sign, .plus)

        // Overlapping transient frames select the candidate with the largest minY still < topInset.
        let overlap = MumboStickySenderHeaderCalculator.resolve(
            candidates: [
                Candidate(groupID: "g-earlier", minY: -120, maxY: 25, headerHeight: 32, hasHeader: true),
                Candidate(groupID: "g-later", minY: -15, maxY: 140, headerHeight: 32, hasHeader: true),
                Candidate(groupID: "g-next", minY: 10, maxY: 180, headerHeight: 32, hasHeader: true),
            ],
            topInset: 0
        )
        XCTAssertEqual(overlap?.groupID, "g-later")
        XCTAssertEqual(overlap?.pushOffset, 0.0)

        // Non-positive headerHeight clamps to safe positive default (32.0).
        let clamped = MumboStickySenderHeaderCalculator.resolve(
            candidates: [
                Candidate(groupID: "g-zero-h", minY: -40, maxY: 20, headerHeight: 0, hasHeader: true),
            ],
            topInset: 0
        )
        XCTAssertEqual(clamped?.pushOffset, -12.0)
    }

    // MARK: - Same-server identity switch isolation

    func testSameServerIdentitySwitchClearsMessagesCacheAndToken() async throws {
        let (store, suite) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, token: "alice-jwt")
        Issue325MockURLProtocol.handler = { req, body in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path.hasSuffix("/api/v1/direct-messages/bob") {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let clientID = (obj?["client_msg_id"] as? String) ?? ""
                let json = """
                {"message":{"id":"pm-alice","seq":1,"client_msg_id":"\(clientID)","scope":"direct","sender_identity":"alice","sender_display_name":"Alice","recipient_identity":"bob","body":"alice private","format":"plain","created_at":"2026-12-25T00:00:00Z"},"deduplicated":false}
                """
                return (self.httpResponse(url: req.url!, status: 201), Data(json.utf8))
            }
            if req.httpMethod == "GET", path.hasSuffix("/api/v1/attachments/att-private") {
                return (
                    self.httpResponse(
                        url: req.url!,
                        status: 200,
                        headers: ["Content-Type": "image/jpeg", "ETag": "\"etag-alice\""]
                    ),
                    Data([0xFF, 0xD8, 0x01, 0xD9])
                )
            }
            if path.hasSuffix("/api/v1/server") {
                let json = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let json = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z"}]}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (self.httpResponse(url: req.url!, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasSuffix("/api/v1/events") {
                return (self.httpResponse(url: req.url!, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 403), Data(#"{"error":{"code":"forbidden","message":"denied"}}"#.utf8))
        }

        _ = await store.sendDirectMessage(to: "bob", displayName: "Bob", body: "alice private")
        let aliceBytes = try await store.loadAttachmentData(id: "att-private", variant: .thumb)
        XCTAssertEqual(aliceBytes, Data([0xFF, 0xD8, 0x01, 0xD9]))
        XCTAssertEqual(store.directMessages(for: "bob").count, 1)
        XCTAssertGreaterThan(store.attachmentCache.cachedByteCount(), 0)

        // Switch directly to a different identity on the SAME server without disconnecting first.
        let charlie = MumboServerBookmark(name: "Test", baseURLString: baseURL.absoluteString, identity: "charlie", displayName: "Charlie")
        await store.connect(to: charlie, autoJoinRoot: false)

        XCTAssertTrue(store.directMessagesByPeer.isEmpty)
        XCTAssertTrue(store.chatMessagesByChannel.isEmpty)
        XCTAssertEqual(store.totalUnreadCount, 0)
        XCTAssertEqual(store.attachmentCache.cachedByteCount(), 0)

        // Without joining as charlie (no active join token), cached attachment MUST fail closed.
        do {
            _ = try await store.loadAttachmentData(id: "att-private", variant: .thumb)
            XCTFail("Expected 401 unauthorized when no active join token is present")
        } catch let MumboAPIError.httpError(code, _, _) {
            XCTAssertEqual(code, 401)
        }
    }

    func testAutoLinkRejectsPrefixedDangerousSchemeURL() {
        let input = "Bad javascript:https://evil.example and good https://ok.example"
        let runs = MumboRestrictedMarkdown.parseInlineWithAutoLinks(input)
        let links = runs.compactMap { run -> URL? in
            if case let .link(_, url) = run { return url }
            return nil
        }
        XCTAssertEqual(links.map(\.absoluteString), ["https://ok.example"])
    }
}
