import Foundation
@testable import MumboCore
import XCTest

final class MessageActionsTests: XCTestCase {
    private actor RequestLog {
        var entries: [(method: String, path: String, body: Data?)] = []
        func record(_ request: URLRequest) {
            var body = request.httpBody
            if body == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                let bufferSize = 4096
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate() }
                while stream.hasBytesAvailable {
                    let count = stream.read(buffer, maxLength: bufferSize)
                    if count > 0 {
                        data.append(buffer, count: count)
                    } else {
                        break
                    }
                }
                body = data.isEmpty ? nil : data
            }
            entries.append((
                method: request.httpMethod ?? "",
                path: request.url?.path ?? "",
                body: body
            ))
        }
        func snapshot() -> [(method: String, path: String, body: Data?)] { entries }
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

    private actor StreamController {
        var continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
        var waiters: [CheckedContinuation<Void, Never>] = []
        func set(_ c: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) {
            continuation = c
            let pending = waiters
            waiters.removeAll()
            for w in pending { w.resume() }
        }
        func waitUntilReady() async {
            if continuation != nil { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func yield(_ event: MumboServerEvent) { continuation?.yield(event) }
        func finish() { continuation?.finish() }
    }

    override func tearDown() {
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = nil
        }
        super.tearDown()
    }

    private let baseURL = URL(string: "http://127.0.0.1:8080")!

    private func makeHTTPResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private func makeClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    @MainActor
    private func makeStore(
        streamController: StreamController? = nil
    ) -> (MumboSessionStore, String) {
        let suite = "mumbo.tests.message-actions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let client = makeClient()
        let factory: (@Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error>)?
        if let controller = streamController {
            factory = { @Sendable _, _, _ in
                AsyncThrowingStream { continuation in
                    Task { await controller.set(continuation) }
                }
            }
        } else {
            factory = nil
        }
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs,
            authenticatedEventStreamFactory: factory,
            apiClientFactory: { _ in client }
        )
        return (store, suite)
    }

    @MainActor
    private func connectAndJoin(
        store: MumboSessionStore,
        identity: String = "alice",
        displayName: String = "Alice",
        manageMessages: Bool = false,
        extraHandler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)?
    ) async {
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = { req in
                let path = req.url?.path ?? ""
                if path.hasSuffix("/api/v1/server") {
                    let json = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if path.hasSuffix("/api/v1/channels") {
                    let json = """
                    {"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"room-root","created_at":"2026-12-26T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":false,"manage_messages":\(manageMessages)}}]}
                    """
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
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
                if let custom = try extraHandler(req) {
                    return custom
                }
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"messages":[],"has_more":false,"conversations":[]}"#.utf8))
            }
        }

        await store.connect(
            to: MumboServerBookmark(
                name: "Local",
                baseURLString: baseURL.absoluteString,
                identity: identity,
                displayName: displayName
            ),
            autoJoinRoot: true
        )
    }

    private func loadFixture(_ name: String) throws -> Data {
        let fixturesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("protocol")
            .appendingPathComponent("fixtures")
        return try Data(contentsOf: fixturesDir.appendingPathComponent(name))
    }

    // MARK: - 1. DTOs & Server Fixtures

    func testEffectivePermissionsDecodesManageMessagesWithFallback() throws {
        let withField = Data(#"{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"manage_messages":true}"#.utf8)
        let decodedWith = try JSONDecoder().decode(EffectivePermissions.self, from: withField)
        XCTAssertTrue(decodedWith.manageMessages)

        let withoutField = Data(#"{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false}"#.utf8)
        let decodedWithout = try JSONDecoder().decode(EffectivePermissions.self, from: withoutField)
        XCTAssertFalse(decodedWithout.manageMessages)
    }

    func testSSEFixturesDecodeUpdatedDeletedAndReactionsEvents() throws {
        let decoder = JSONDecoder()

        let updatedEvent = try decoder.decode(MumboServerEvent.self, from: try loadFixture("sse_message_updated.json"))
        XCTAssertEqual(updatedEvent.type, "message_updated")
        XCTAssertEqual(updatedEvent.message?.id, "msg-1001")
        XCTAssertEqual(updatedEvent.message?.editedAt, "2026-12-24T12:08:00Z")

        let deletedEvent = try decoder.decode(MumboServerEvent.self, from: try loadFixture("sse_message_deleted.json"))
        XCTAssertEqual(deletedEvent.type, "message_deleted")
        XCTAssertEqual(deletedEvent.message?.id, "msg-1001")
        XCTAssertEqual(deletedEvent.message?.deletedAt, "2026-12-24T12:09:00Z")

        let reactionEvent = try decoder.decode(MumboServerEvent.self, from: try loadFixture("sse_message_reactions_updated.json"))
        XCTAssertEqual(reactionEvent.type, "message_reactions_updated")
        XCTAssertEqual(reactionEvent.reaction?.messageID, "msg-1001")
        XCTAssertEqual(reactionEvent.reaction?.emoji, "👍")
        XCTAssertEqual(reactionEvent.reaction?.count, 2)
        XCTAssertEqual(reactionEvent.reaction?.actor, "bob")
        XCTAssertEqual(reactionEvent.reaction?.action, "added")
    }

    func testChatMessageCodableRoundTripWithActionsMetadata() throws {
        let original = MumboChatMessage(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000099")!,
            serverMessageID: "msg-99",
            seq: 12,
            senderID: "alice",
            senderName: "Alice",
            channelID: "root",
            body: "Updated text",
            format: .plain,
            sentAt: Date(timeIntervalSince1970: 1_700_000_000),
            replyToID: "msg-10",
            editedAt: Date(timeIntervalSince1970: 1_700_000_060),
            deletedAt: nil,
            reactions: [MumboReactionSummary(emoji: "👍", count: 3, reactedByMe: true)]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MumboChatMessage.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertTrue(decoded.isEdited)
        XCTAssertFalse(decoded.isDeleted)
    }

    // MARK: - 2. Reaction Policy & Direct Fail-Closed Auth

    func testReactionPolicyPreservesOtherActorsReactedByMeFlag() {
        let initial = [MumboReactionSummary(emoji: "👍", count: 1, reactedByMe: true)]
        let bobAdded = MumboReactionPolicy.applyingServerEvent(
            to: initial,
            emoji: "👍",
            count: 2,
            actor: "bob",
            action: "added",
            localIdentity: "alice"
        )
        XCTAssertEqual(bobAdded, [MumboReactionSummary(emoji: "👍", count: 2, reactedByMe: true)])

        let bobRemoved = MumboReactionPolicy.applyingServerEvent(
            to: bobAdded,
            emoji: "👍",
            count: 1,
            actor: "bob",
            action: "removed",
            localIdentity: "alice"
        )
        XCTAssertEqual(bobRemoved, [MumboReactionSummary(emoji: "👍", count: 1, reactedByMe: true)])

        let selfRemoved = MumboReactionPolicy.applyingServerEvent(
            to: bobRemoved,
            emoji: "👍",
            count: 0,
            actor: "alice",
            action: "removed",
            localIdentity: "alice"
        )
        XCTAssertTrue(selfRemoved.isEmpty)
    }

    func testDirectReactionPeerResolutionFailsClosed() {
        let selfActed = MumboMessageReactionsUpdatedPayload(
            messageID: "dm-1", scope: "direct", peerIdentity: "bob",
            emoji: "❤️", count: 1, actor: "alice", action: "added", updatedAt: "2026-12-27T00:00:00Z"
        )
        XCTAssertEqual(MumboReactionPolicy.resolveAuthorizedDirectPeer(for: selfActed, localIdentity: "alice"), "bob")

        let bobActed = MumboMessageReactionsUpdatedPayload(
            messageID: "dm-1", scope: "direct", peerIdentity: "alice",
            emoji: "❤️", count: 2, actor: "bob", action: "added", updatedAt: "2026-12-27T00:00:00Z"
        )
        XCTAssertEqual(MumboReactionPolicy.resolveAuthorizedDirectPeer(for: bobActed, localIdentity: "alice"), "bob")

        let unrelated = MumboMessageReactionsUpdatedPayload(
            messageID: "dm-1", scope: "direct", peerIdentity: "charlie",
            emoji: "❤️", count: 1, actor: "bob", action: "added", updatedAt: "2026-12-27T00:00:00Z"
        )
        XCTAssertNil(MumboReactionPolicy.resolveAuthorizedDirectPeer(for: unrelated, localIdentity: "alice"))
    }

    // MARK: - 3. APIClient Routes & Percent-Encoding

    func testAPIClientEditDeleteAndReactionRoutes() async throws {
        let log = RequestLog()
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = { req in
                Task { await log.record(req) }
                let path = req.url?.path ?? ""
                if req.httpMethod == "DELETE" && !path.contains("/reactions/") {
                    let json = #"{"message":{"id":"msg-1","seq":1,"client_msg_id":"c1","scope":"channel","channel_id":"root","sender_identity":"alice","body":"","format":"plain","created_at":"2026-12-27T00:00:00Z","deleted_at":"2026-12-27T00:01:00Z"},"deleted":true,"already_deleted":false}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if path.contains("/reactions/") {
                    let json = #"{"message_id":"msg-1","scope":"channel","channel_id":"root","emoji":"👍","count":1,"action":"added","changed":true,"reactions":[{"emoji":"👍","count":1,"reacted_by_me":true}]}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                let json = #"{"message":{"id":"msg-1","seq":1,"client_msg_id":"c1","scope":"channel","channel_id":"root","sender_identity":"alice","body":"Edited","format":"plain","created_at":"2026-12-27T00:00:00Z","edited_at":"2026-12-27T00:01:00Z"},"deduplicated":false}"#
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
            }
        }

        let client = makeClient()
        _ = try await client.editChannelMessage(
            channelID: "root",
            messageID: "msg-1",
            request: UpdateMessageRequest(body: "Edited"),
            bearerToken: "tok"
        )
        _ = try await client.addChannelReaction(
            channelID: "root",
            messageID: "msg-1",
            emoji: "👍",
            bearerToken: "tok"
        )
        _ = try await client.removeChannelReaction(
            channelID: "root",
            messageID: "msg-1",
            emoji: "❤️",
            bearerToken: "tok"
        )
        _ = try await client.deleteChannelMessage(
            channelID: "root",
            messageID: "msg-1",
            bearerToken: "tok"
        )

        let entries = await log.snapshot()
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries[0].method, "PATCH")
        XCTAssertEqual(entries[0].path, "/api/v1/channels/root/messages/msg-1")
        XCTAssertEqual(entries[1].method, "PUT")
        XCTAssertTrue(entries[1].path.hasPrefix("/api/v1/channels/root/messages/msg-1/reactions/"))
        XCTAssertEqual(entries[2].method, "DELETE")
        XCTAssertTrue(entries[2].path.hasPrefix("/api/v1/channels/root/messages/msg-1/reactions/"))
        XCTAssertEqual(entries[3].method, "DELETE")
        XCTAssertEqual(entries[3].path, "/api/v1/channels/root/messages/msg-1")
    }

    // MARK: - 4. SessionStore Reply, Optimistic Edit/Delete/Reaction & Rollback

    @MainActor
    func testSessionStoreReplyEditDeleteAndRollback() async {
        let log = RequestLog()
        let failNextMutation = NSLock()
        nonisolated(unsafe) var shouldFail = false

        let (store, suite) = makeStore()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice", manageMessages: true) { req in
            Task { await log.record(req) }
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path.hasSuffix("/api/v1/channels/root/messages") {
                let json = #"{"message":{"id":"msg-1","seq":1,"client_msg_id":"00000000-0000-4000-8000-000000000001","scope":"channel","channel_id":"root","sender_identity":"alice","sender_display_name":"Alice","body":"Hello","format":"plain","reply_to_id":"msg-0","created_at":"2026-12-27T00:00:00Z"},"deduplicated":false}"#
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.contains("/api/v1/channels/root/messages/msg-1") {
                failNextMutation.lock()
                let fail = shouldFail
                failNextMutation.unlock()
                if fail {
                    return (self.makeHTTPResponse(url: req.url!, status: 500), Data(#"{"error":{"code":"internal_error","message":"boom"}}"#.utf8))
                }
                if req.httpMethod == "PATCH" {
                    let json = #"{"message":{"id":"msg-1","seq":1,"client_msg_id":"00000000-0000-4000-8000-000000000001","scope":"channel","channel_id":"root","sender_identity":"alice","sender_display_name":"Alice","body":"Hello v2","format":"plain","reply_to_id":"msg-0","created_at":"2026-12-27T00:00:00Z","edited_at":"2026-12-27T00:02:00Z"},"deduplicated":false}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if req.httpMethod == "PUT" && path.contains("/reactions/") {
                    let json = #"{"message_id":"msg-1","scope":"channel","channel_id":"root","emoji":"👍","count":1,"action":"added","changed":true,"reactions":[{"emoji":"👍","count":1,"reacted_by_me":true}]}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
                if req.httpMethod == "DELETE" && !path.contains("/reactions/") {
                    let json = #"{"message":{"id":"msg-1","seq":1,"client_msg_id":"00000000-0000-4000-8000-000000000001","scope":"channel","channel_id":"root","sender_identity":"alice","sender_display_name":"Alice","body":"","format":"plain","created_at":"2026-12-27T00:00:00Z","deleted_at":"2026-12-27T00:03:00Z"},"deleted":true,"already_deleted":false}"#
                    return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
                }
            }
            return nil
        }

        // Send reply
        let sent = await store.sendChatMessage("Hello", channelID: "root", replyToID: "msg-0")
        XCTAssertTrue(sent)
        let msg = try? XCTUnwrap(store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" }))
        XCTAssertEqual(msg?.replyToID, "msg-0")

        // Verify reply_to_id was sent in POST body
        let entries = await log.snapshot()
        if let postBody = entries.first(where: { $0.method == "POST" })?.body,
           let obj = try? JSONSerialization.jsonObject(with: postBody) as? [String: Any] {
            XCTAssertEqual(obj["reply_to_id"] as? String, "msg-0")
        } else {
            XCTFail("Expected POST body containing reply_to_id")
        }

        // Successful edit
        let editedOK = await store.editChannelMessage(messageID: "msg-1", channelID: "root", body: "Hello v2")
        XCTAssertTrue(editedOK)
        XCTAssertEqual(store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.body, "Hello v2")
        XCTAssertTrue(store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.isEdited == true)

        // Successful reaction
        let reactedOK = await store.toggleChannelReaction(messageID: "msg-1", channelID: "root", emoji: "👍")
        XCTAssertTrue(reactedOK)
        XCTAssertEqual(
            store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.reactions,
            [MumboReactionSummary(emoji: "👍", count: 1, reactedByMe: true)]
        )

        // Failing edit rolls back & emits error toast
        failNextMutation.withLock { shouldFail = true }
        let editedFail = await store.editChannelMessage(messageID: "msg-1", channelID: "root", body: "Will fail")
        XCTAssertFalse(editedFail)
        XCTAssertEqual(store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.body, "Hello v2")
        XCTAssertEqual(store.toast?.type, .error)

        // Failing reaction rolls back
        let reactFail = await store.toggleChannelReaction(messageID: "msg-1", channelID: "root", emoji: "👍")
        XCTAssertFalse(reactFail)
        XCTAssertEqual(
            store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.reactions,
            [MumboReactionSummary(emoji: "👍", count: 1, reactedByMe: true)]
        )

        // Failing delete rolls back
        let deleteFail = await store.deleteChannelMessage(messageID: "msg-1", channelID: "root")
        XCTAssertFalse(deleteFail)
        XCTAssertFalse(store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })?.isDeleted ?? true)

        // Successful delete clears body and reactions
        failNextMutation.withLock { shouldFail = false }
        let deleteOK = await store.deleteChannelMessage(messageID: "msg-1", channelID: "root")
        XCTAssertTrue(deleteOK)
        let tomb = store.timelineMessages(for: "root").first(where: { $0.serverMessageID == "msg-1" })
        XCTAssertTrue(tomb?.isDeleted == true)
        XCTAssertEqual(tomb?.body, "")
        XCTAssertTrue(tomb?.reactions.isEmpty == true)
    }

    @MainActor
    func testSSEUpdatesChannelAndDirectMessagesInPlace() async throws {
        let controller = StreamController()
        let (store, suite) = makeStore(streamController: controller)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice", manageMessages: false) { req in
            if (req.url?.path ?? "").hasSuffix("/api/v1/direct-messages") {
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(#"{"conversations":[]}"#.utf8))
            }
            return nil
        }
        await controller.waitUntilReady()
        try? await Task.sleep(for: .milliseconds(50))

        // Seed channel message via SSE
        let channelMsg = MumboMessage(
            id: "ch-1", seq: 1, clientMsgID: "00000000-0000-4000-8000-000000000011",
            scope: .channel, channelID: "root", senderIdentity: "bob", senderDisplayName: "Bob",
            body: "Original", createdAt: "2026-12-27T00:00:00Z"
        )
        await controller.yield(MumboServerEvent(id: 1, type: "message_created", channelID: "root", message: channelMsg))

        // Seed DM message via SSE
        let dmMsg = MumboMessage(
            id: "dm-1", seq: 1, clientMsgID: "00000000-0000-4000-8000-000000000022",
            scope: .direct, senderIdentity: "bob", senderDisplayName: "Bob", recipientIdentity: "alice",
            body: "Secret hi", createdAt: "2026-12-27T00:00:00Z"
        )
        await controller.yield(MumboServerEvent(id: 2, type: "direct_message_created", message: dmMsg))
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(store.directConversations.first(where: { $0.peerIdentity == "bob" })?.lastMessagePreview, "Secret hi")

        // Update channel message via SSE `message_updated`
        let editedChannelMsg = MumboMessage(
            id: "ch-1", seq: 1, clientMsgID: "00000000-0000-4000-8000-000000000011",
            scope: .channel, channelID: "root", senderIdentity: "bob", senderDisplayName: "Bob",
            body: "Original fixed", createdAt: "2026-12-27T00:00:00Z", editedAt: "2026-12-27T00:01:00Z"
        )
        await controller.yield(MumboServerEvent(id: 3, type: "message_updated", channelID: "root", message: editedChannelMsg))

        // Reaction event on channel message
        await controller.yield(MumboServerEvent(
            id: 4, type: "message_reactions_updated", channelID: "root", identity: "bob", action: "added",
            reaction: MumboMessageReactionsUpdatedPayload(
                messageID: "ch-1", scope: "channel", channelID: "root",
                emoji: "🎉", count: 1, actor: "bob", action: "added", updatedAt: "2026-12-27T00:01:30Z"
            )
        ))

        // Reaction event on DM message
        await controller.yield(MumboServerEvent(
            type: "message_reactions_updated", identity: "bob", action: "added",
            reaction: MumboMessageReactionsUpdatedPayload(
                messageID: "dm-1", scope: "direct", peerIdentity: "alice",
                emoji: "❤️", count: 1, actor: "bob", action: "added", updatedAt: "2026-12-27T00:01:40Z"
            )
        ))

        // Delete DM via SSE
        let deletedDM = MumboMessage(
            id: "dm-1", seq: 1, clientMsgID: "00000000-0000-4000-8000-000000000022",
            scope: .direct, senderIdentity: "bob", senderDisplayName: "Bob", recipientIdentity: "alice",
            body: "", createdAt: "2026-12-27T00:00:00Z", deletedAt: "2026-12-27T00:02:00Z"
        )
        await controller.yield(MumboServerEvent(type: "direct_message_deleted", message: deletedDM))
        try? await Task.sleep(for: .milliseconds(150))

        let chList = store.timelineMessages(for: "root")
        XCTAssertEqual(chList.count, 1)
        let ch = try XCTUnwrap(chList.first)
        XCTAssertEqual(ch.body, "Original fixed")
        XCTAssertTrue(ch.isEdited)
        XCTAssertEqual(ch.reactions, [MumboReactionSummary(emoji: "🎉", count: 1, reactedByMe: false)])

        let dmList = store.directMessages(for: "bob")
        XCTAssertEqual(dmList.count, 1)
        let dm = try XCTUnwrap(dmList.first)
        XCTAssertTrue(dm.isDeleted)
        XCTAssertEqual(dm.body, "")
        XCTAssertTrue(dm.reactions.isEmpty)
        XCTAssertEqual(store.directConversations.first(where: { $0.peerIdentity == "bob" })?.lastMessagePreview, "")

        await controller.finish()
    }

    @MainActor
    func testHistoryRefreshReconcilesEditedDeletedAndReactions() async {
        let phase = NSLock()
        nonisolated(unsafe) var updatedHistory = false
        let (store, suite) = makeStore()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice") { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/api/v1/channels/root/messages") {
                phase.lock()
                let isUpdated = updatedHistory
                phase.unlock()
                let json: String
                if isUpdated {
                    json = #"{"messages":[{"id":"m1","seq":1,"client_msg_id":"00000000-0000-4000-8000-000000000033","scope":"channel","channel_id":"root","sender_identity":"bob","sender_display_name":"Bob","body":"After reconnect","format":"plain","created_at":"2026-12-27T00:00:00Z","edited_at":"2026-12-27T00:05:00Z","reactions":[{"emoji":"😂","count":2,"reacted_by_me":true}]}],"has_more":false}"#
                } else {
                    json = #"{"messages":[{"id":"m1","seq":1,"client_msg_id":"00000000-0000-4000-8000-000000000033","scope":"channel","channel_id":"root","sender_identity":"bob","sender_display_name":"Bob","body":"Before disconnect","format":"plain","created_at":"2026-12-27T00:00:00Z"}],"has_more":false}"#
                }
                return (self.makeHTTPResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            return nil
        }

        await store.loadChannelHistory(channelID: "root")
        XCTAssertEqual(store.timelineMessages(for: "root").first?.body, "Before disconnect")

        phase.withLock { updatedHistory = true }
        await store.loadChannelHistory(channelID: "root")

        let msgs = store.timelineMessages(for: "root")
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].body, "After reconnect")
        XCTAssertTrue(msgs[0].isEdited)
        XCTAssertEqual(msgs[0].reactions, [MumboReactionSummary(emoji: "😂", count: 2, reactedByMe: true)])
    }
}
