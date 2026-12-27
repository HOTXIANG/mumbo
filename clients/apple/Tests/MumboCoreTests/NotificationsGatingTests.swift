import Foundation
import XCTest
@testable import MumboCore

@MainActor
final class NotificationsGatingTests: XCTestCase {
    private final class StreamBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?

        func set(_ continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) {
            lock.withLock { self.continuation = continuation }
        }

        func yield(_ event: MumboServerEvent) {
            lock.withLock { _ = continuation?.yield(event) }
        }

        func finish() {
            let existing = lock.withLock {
                let current = continuation
                continuation = nil
                return current
            }
            existing?.finish()
        }
    }

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        static let lock = NSLock()
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let handler = Self.lock.withLock { Self.handler }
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
        StubURLProtocol.lock.withLock { StubURLProtocol.handler = nil }
        super.tearDown()
    }

    private func makeStore(
        streamFactory: @escaping @Sendable (MumboAPIClient, String?, String?) -> AsyncThrowingStream<MumboServerEvent, Error>,
        historyMessages: [MumboMessage] = []
    ) -> (MumboSessionStore, String) {
        let suite = "com.mumbo.notif-gating.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let transport = MockVoiceTransport()
        let encodedHistory: Data = {
            let payload = MessageListResponse(messages: historyMessages, nextCursor: nil, hasMore: false)
            return (try? JSONEncoder().encode(payload)) ?? Data("{\"messages\":[],\"has_more\":false}".utf8)
        }()
        StubURLProtocol.lock.withLock {
            StubURLProtocol.handler = { request in
                let path = request.url?.path ?? ""
                let data: Data
                if path.hasSuffix("/api/v1/server") {
                    data = Data(#"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}"#.utf8)
                } else if path.hasSuffix("/api/v1/channels") {
                    data = Data(#"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"room-root","created_at":"2026-12-26T00:00:00Z"},{"id":"dev","parent_id":"root","name":"Dev","description":"","position":1,"max_users":0,"room_name":"room-dev","created_at":"2026-12-26T00:00:00Z"}]}"#.utf8)
                } else if path.hasSuffix("/api/v1/presence") {
                    data = Data(#"{"participants":[]}"#.utf8)
                } else if path.hasSuffix("/token") {
                    data = Data(#"{"url":"ws://127.0.0.1:7880","token":"jwt-test-token","channel_id":"root","room_name":"room-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-27T01:00:00Z"}"#.utf8)
                } else if path.hasSuffix("/api/v1/direct-messages") {
                    data = Data(#"{"conversations":[]}"#.utf8)
                } else if path.hasSuffix("/messages") {
                    data = encodedHistory
                } else {
                    data = Data(#"{"messages":[],"has_more":false}"#.utf8)
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, data)
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: streamFactory,
            apiClientFactory: { baseURL in
                MumboAPIClient(baseURL: baseURL, session: session)
            }
        )
        return (store, suite)
    }

    private func connectAndJoin(_ store: MumboSessionStore, identity: String = "alice") async {
        let bookmark = MumboServerBookmark(
            name: "Local",
            baseURLString: "https://example.test",
            identity: identity,
            displayName: identity.capitalized
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        store.setActiveJoinToken("test-token")
    }

    func testHideMessageTextPreferencePersistenceAndLegacyDecode() throws {
        let suite = "com.mumbo.notif-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyJSON = """
        {
          "userJoinedChannel": true,
          "userLeftChannel": true,
          "userJoinedServer": false,
          "userLeftServer": false,
          "channelMessage": true,
          "directMessage": true,
          "serverDisconnected": true,
          "mutedOrDeafenedByAdmin": true
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(MumboNotificationPreferences.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.hideMessageText)

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs.notificationPreferences.hideMessageText)
        prefs.notificationPreferences.hideMessageText = true

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(reloaded.notificationPreferences.hideMessageText)
    }

    func testShouldNotifyMentionRespectsFocus() {
        XCTAssertTrue(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: true,
            isFromSelf: false,
            isIgnored: false,
            isMentioningSelf: true,
            isFocused: false
        ))
        XCTAssertFalse(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: true,
            isFromSelf: false,
            isIgnored: false,
            isMentioningSelf: true,
            isFocused: true
        ))
    }

    func testMentionAndDirectMessageGatingBadgeAndReadCallbacks() async {
        let streamBox = StreamBox()
        let (store, suite) = makeStore(streamFactory: { _, _, _ in
            AsyncThrowingStream { continuation in streamBox.set(continuation) }
        })
        defer {
            streamBox.finish()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        await connectAndJoin(store, identity: "alice")
        try? await Task.sleep(nanoseconds: 120_000_000)

        store.preferences.notificationsEnabled = true
        store.preferences.notificationPreferences.chatMention = true
        store.preferences.notificationPreferences.directMessage = true
        store.setParticipantIgnored(id: "troll", ignored: true)
        store.setApplicationActive(true)
        store.setFocusedChannel("root")

        var mentions: [(MumboChatMessage, String)] = []
        var dms: [(MumboChatMessage, String)] = []
        var readChannels: [String] = []
        var readPeers: [String] = []

        store.onMentionNotification = { msg, ch in mentions.append((msg, ch)) }
        store.onDirectMessageNotification = { msg, peer in dms.append((msg, peer)) }
        store.onChannelConversationRead = { readChannels.append($0) }
        store.onDirectConversationRead = { readPeers.append($0) }

        readChannels.removeAll()
        readPeers.removeAll()

        let secretMention = "mention-secret-body-123"

        // 1. Focused active channel mention -> suppressed
        streamBox.yield(MumboServerEvent(
            id: 10,
            type: "message_created",
            channelID: "root",
            message: MumboMessage(
                id: "m-focused",
                seq: 1,
                clientMsgID: "c-focused",
                scope: .channel,
                channelID: "root",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "hi @alice",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:00Z"
            )
        ))

        // 2. Non-mention in another channel -> no notification, does NOT affect Dock badge
        streamBox.yield(MumboServerEvent(
            id: 11,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-plain",
                seq: 2,
                clientMsgID: "c-plain",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "regular message",
                format: .plain,
                createdAt: "2026-12-27T01:00:01Z"
            )
        ))

        // 3. Mention in another channel -> notifies and increments badge
        streamBox.yield(MumboServerEvent(
            id: 12,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-dev",
                seq: 3,
                clientMsgID: "c-dev",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice \(secretMention)",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:02Z"
            )
        ))

        // 4. Mention from ignored user -> suppressed
        streamBox.yield(MumboServerEvent(
            id: 13,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-ignored",
                seq: 4,
                clientMsgID: "c-ignored",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "troll",
                senderDisplayName: "Troll",
                body: "@alice spam",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:03Z"
            )
        ))

        // 5. Mention from self -> suppressed
        streamBox.yield(MumboServerEvent(
            id: 14,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-self",
                seq: 5,
                clientMsgID: "c-self",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "alice",
                senderDisplayName: "Alice",
                body: "@all note",
                format: .plain,
                mentionAll: true,
                createdAt: "2026-12-27T01:00:04Z"
            )
        ))

        // 6. Replayed event (id <= 14) -> suppressed
        streamBox.yield(MumboServerEvent(
            id: 9,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-replayed",
                seq: 0,
                clientMsgID: "c-replayed",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice old replayed",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-26T23:00:00Z"
            )
        ))

        // 7. Duplicate event ID / message -> suppressed
        streamBox.yield(MumboServerEvent(
            id: 12,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-dev",
                seq: 3,
                clientMsgID: "c-dev",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice \(secretMention)",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:02Z"
            )
        ))

        // 8. Backgrounded app on focused channel -> notifies and increments badge
        try? await Task.sleep(nanoseconds: 150_000_000)
        store.setApplicationActive(false)
        streamBox.yield(MumboServerEvent(
            id: 15,
            type: "message_created",
            channelID: "root",
            message: MumboMessage(
                id: "m-bg",
                seq: 6,
                clientMsgID: "c-bg",
                scope: .channel,
                channelID: "root",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice while away",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:05Z"
            )
        ))

        // 9. DM while app is backgrounded -> notifies and increments badge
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
                body: "dm-secret-body-456",
                format: .plain,
                createdAt: "2026-12-27T01:00:06Z"
            )
        ))

        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(mentions.compactMap { $0.0.serverMessageID }, ["m-dev", "m-bg"])
        XCTAssertEqual(mentions.map { $0.1 }, ["dev", "root"])
        XCTAssertEqual(dms.compactMap { $0.0.serverMessageID }, ["dm-1"])
        XCTAssertEqual(dms.map { $0.1 }, ["maya"])
        XCTAssertEqual(store.totalUnreadBadgeCount, 3)

        // Returning active clears focused channel ("root") only
        store.setApplicationActive(true)
        XCTAssertEqual(readChannels, ["root"])
        XCTAssertEqual(store.unreadMentionCount(forChannel: "root"), 0)
        XCTAssertEqual(store.totalUnreadBadgeCount, 2)

        // Focusing Maya's DM clears DM unread and triggers read callback
        store.setFocusedDirectPeer("maya")
        XCTAssertEqual(readPeers, ["maya"])
        XCTAssertEqual(store.totalUnreadBadgeCount, 1)

        // While viewing Maya's DM, underlying channel mention MUST notify and NOT be cleared by setFocusedChannel
        store.setFocusedChannel("dev")
        XCTAssertEqual(store.unreadMentionCount(forChannel: "dev"), 1)
        XCTAssertFalse(readChannels.contains("dev"))

        // Closing DM clears underlying channel ("dev")
        store.setFocusedDirectPeer(nil)
        XCTAssertEqual(store.unreadMentionCount(forChannel: "dev"), 0)
        XCTAssertTrue(readChannels.contains("dev"))
        XCTAssertEqual(store.totalUnreadBadgeCount, 0)

        // Pending destination round-trip
        store.requestOpenNotificationDestination(.directMessage(peerIdentity: "maya", displayName: "Maya"))
        XCTAssertEqual(
            store.consumePendingNotificationDestination(),
            .directMessage(peerIdentity: "maya", displayName: "Maya")
        )
        XCTAssertNil(store.consumePendingNotificationDestination())

        // Zero body leakage in diagnostics log
        let diagDump = MumboDiagnosticsLogBuffer.shared.entries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(diagDump.contains(secretMention))
        XCTAssertFalse(diagDump.contains("dm-secret-body-456"))
    }

    func testHistoryLoadedMentionDoesNotNotify() async {
        let historyMsg = MumboMessage(
            id: "hist-1",
            seq: 1,
            clientMsgID: "hist-c-1",
            scope: .channel,
            channelID: "dev",
            senderIdentity: "bob",
            senderDisplayName: "Bob",
            body: "@alice historical mention",
            format: .plain,
            mentionIdentities: ["alice"],
            createdAt: "2026-12-26T00:00:00Z"
        )
        let (store, suite) = makeStore(
            streamFactory: { _, _, _ in AsyncThrowingStream { _ in } },
            historyMessages: [historyMsg]
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        await connectAndJoin(store, identity: "alice")
        store.preferences.notificationsEnabled = true
        store.preferences.notificationPreferences.chatMention = true

        var notifiedCount = 0
        store.onMentionNotification = { _, _ in notifiedCount += 1 }

        _ = await store.loadChannelHistory(channelID: "dev")
        XCTAssertEqual(notifiedCount, 0)
        XCTAssertEqual(store.totalUnreadBadgeCount, 0)
    }
}
