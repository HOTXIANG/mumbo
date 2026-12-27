import Foundation
import UserNotifications
import XCTest
@testable import MumboCore
@testable import MumboUI

@MainActor
private final class FakeNotificationCenterClient: MumboNotificationCenterClient {
    var delegateSetCount = 0
    var addedRequests: [MumboNotificationRequest] = []
    var deliveredByID: [String: MumboNotificationRequest] = [:]
    var removedIdentifierBatches: [[String]] = []
    var badgeUpdates: [Int] = []

    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        delegateSetCount += 1
    }

    func add(_ request: MumboNotificationRequest) async {
        addedRequests.append(request)
        deliveredByID[request.identifier] = request
    }

    func deliveredNotificationIdentifiers(forThreadIdentifier threadIdentifier: String) async -> [String] {
        deliveredByID.values
            .filter { $0.threadIdentifier == threadIdentifier }
            .map(\.identifier)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedIdentifierBatches.append(identifiers)
        for id in identifiers {
            deliveredByID.removeValue(forKey: id)
        }
    }

    func setBadgeCount(_ count: Int) async {
        badgeUpdates.append(count)
    }
}

private final class NotificationPresenterStubURLProtocol: URLProtocol, @unchecked Sendable {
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

@MainActor
final class NotificationPresenterTests: XCTestCase {
    override func tearDown() {
        NotificationPresenterStubURLProtocol.lock.withLock {
            NotificationPresenterStubURLProtocol.handler = nil
        }
        super.tearDown()
    }

    func testSystemNotificationCenterUnavailableInTestBundle() {
        XCTAssertFalse(MumboNotificationPresenter.isSystemNotificationCenterAvailable)
    }

    func testMentionAndDirectMessageRequestFormattingAndHideMessageText() {
        let presenter = MumboNotificationPresenter(center: FakeNotificationCenterClient())

        let mentionMessage = MumboChatMessage(
            clientMsgID: "c-1",
            serverMessageID: "msg-1",
            senderID: "bob",
            senderName: "Bob",
            channelID: "dev",
            body: "secret mention text",
            mentionIdentities: ["alice"],
            sentAt: Date()
        )

        let visibleMention = presenter.makeMentionRequest(
            message: mentionMessage,
            channelID: "dev",
            channelName: "Dev",
            hideMessageText: false,
            badgeCount: 2
        )
        XCTAssertEqual(visibleMention.identifier, "mumbo.mention.dev.msg-1")
        XCTAssertEqual(visibleMention.title, "Bob")
        XCTAssertEqual(visibleMention.subtitle, "#Dev")
        XCTAssertEqual(visibleMention.body, "secret mention text")
        XCTAssertEqual(visibleMention.threadIdentifier, "channel:dev")
        XCTAssertEqual(visibleMention.badgeCount, 2)
        XCTAssertTrue(visibleMention.usesDefaultSound)

        let hiddenMention = presenter.makeMentionRequest(
            message: mentionMessage,
            channelID: "dev",
            channelName: "Dev",
            hideMessageText: true,
            badgeCount: 2
        )
        XCTAssertEqual(hiddenMention.title, "Bob")
        XCTAssertEqual(hiddenMention.subtitle, "#Dev")
        XCTAssertEqual(hiddenMention.body, "")

        let attachmentDM = MumboChatMessage(
            clientMsgID: "dc-1",
            serverMessageID: "dm-1",
            senderID: "maya",
            senderName: "Maya",
            recipientID: "alice",
            channelID: "root",
            body: "   ",
            kind: .directMessage,
            attachmentIDs: ["att-1"],
            sentAt: Date()
        )

        let visibleAttachmentDM = presenter.makeDirectMessageRequest(
            message: attachmentDM,
            peerIdentity: "maya",
            hideMessageText: false,
            badgeCount: 3,
            conversationLabel: "Direct Message",
            attachmentFallbackText: "Sent an attachment"
        )
        XCTAssertEqual(visibleAttachmentDM.identifier, "mumbo.dm.maya.dm-1")
        XCTAssertEqual(visibleAttachmentDM.title, "Maya")
        XCTAssertEqual(visibleAttachmentDM.subtitle, "Direct Message")
        XCTAssertEqual(visibleAttachmentDM.body, "Sent an attachment")

        let hiddenAttachmentDM = presenter.makeDirectMessageRequest(
            message: attachmentDM,
            peerIdentity: "maya",
            hideMessageText: true,
            badgeCount: 3,
            conversationLabel: "Direct Message",
            attachmentFallbackText: "Sent an attachment"
        )
        XCTAssertEqual(hiddenAttachmentDM.body, "")
    }

    func testNotificationResponseRoutingAndInvalidPayloadSafety() {
        let presenter = MumboNotificationPresenter(center: FakeNotificationCenterClient())
        var activated: [MumboNotificationDestination] = []
        presenter.onActivateDestination = { activated.append($0) }

        XCTAssertTrue(presenter.handleNotificationResponse(userInfo: [
            MumboNotificationPayloadKey.kind: MumboNotificationKind.mention.rawValue,
            MumboNotificationPayloadKey.channelID: "dev",
            MumboNotificationPayloadKey.senderName: "Bob"
        ]))
        XCTAssertTrue(presenter.handleNotificationResponse(userInfo: [
            MumboNotificationPayloadKey.kind: MumboNotificationKind.directMessage.rawValue,
            MumboNotificationPayloadKey.peerIdentity: "maya",
            MumboNotificationPayloadKey.senderName: "Maya"
        ]))
        XCTAssertFalse(presenter.handleNotificationResponse(userInfo: [:]))
        XCTAssertFalse(presenter.handleNotificationResponse(userInfo: [
            MumboNotificationPayloadKey.kind: "unknown"
        ]))
        XCTAssertFalse(presenter.handleNotificationResponse(userInfo: [
            MumboNotificationPayloadKey.kind: MumboNotificationKind.mention.rawValue,
            MumboNotificationPayloadKey.channelID: "   "
        ]))

        XCTAssertEqual(activated, [
            .channel(channelID: "dev"),
            .directMessage(peerIdentity: "maya", displayName: "Maya")
        ])
    }

    func testReadConversationClearsOnlyItsDeliveredNotificationsAndSyncsBadge() async {
        let fake = FakeNotificationCenterClient()
        let presenter = MumboNotificationPresenter(center: fake)

        let devMention = MumboChatMessage(
            clientMsgID: "c-1",
            serverMessageID: "m-1",
            senderID: "bob",
            senderName: "Bob",
            channelID: "dev",
            body: "ping @alice",
            mentionIdentities: ["alice"],
            sentAt: Date()
        )
        let mayaDM = MumboChatMessage(
            clientMsgID: "dc-1",
            serverMessageID: "dm-1",
            senderID: "maya",
            senderName: "Maya",
            recipientID: "alice",
            channelID: "root",
            body: "hello privately",
            kind: .directMessage,
            sentAt: Date()
        )

        await presenter.postMention(
            message: devMention,
            channelID: "dev",
            channelName: "Dev",
            hideMessageText: false,
            badgeCount: 1
        )
        await presenter.postDirectMessage(
            message: mayaDM,
            peerIdentity: "maya",
            hideMessageText: false,
            badgeCount: 2,
            conversationLabel: "Direct Message"
        )

        XCTAssertEqual(fake.deliveredByID.count, 2)
        XCTAssertEqual(fake.badgeUpdates, [1, 2])

        await presenter.clearDeliveredNotifications(forChannel: "dev")
        await presenter.syncBadgeCount(1)
        XCTAssertEqual(fake.deliveredByID.count, 1)
        XCTAssertNotNil(fake.deliveredByID["mumbo.dm.maya.dm-1"])
        XCTAssertEqual(fake.badgeUpdates.last, 1)

        await presenter.clearDeliveredNotifications(forDirectPeer: "maya")
        await presenter.syncBadgeCount(0)
        XCTAssertTrue(fake.deliveredByID.isEmpty)
        XCTAssertEqual(fake.badgeUpdates.last, 0)
    }

    func testBindToStorePostsHidesClearsAndActivates() async {
        let suite = "com.mumbo.presenter-bind.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        NotificationPresenterStubURLProtocol.lock.withLock {
            NotificationPresenterStubURLProtocol.handler = { request in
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
                } else {
                    data = Data(#"{"messages":[],"has_more":false}"#.utf8)
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, data)
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NotificationPresenterStubURLProtocol.self]
        let session = URLSession(configuration: config)

        final class StreamBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
            func set(_ c: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) {
                lock.withLock { continuation = c }
            }
            func yield(_ e: MumboServerEvent) {
                lock.withLock { _ = continuation?.yield(e) }
            }
            func finish() {
                let c = lock.withLock { let old = continuation; continuation = nil; return old }
                c?.finish()
            }
        }
        let streamBox = StreamBox()
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, _ in
                AsyncThrowingStream { continuation in
                    streamBox.set(continuation)
                }
            },
            apiClientFactory: { baseURL in
                MumboAPIClient(baseURL: baseURL, session: session)
            }
        )
        defer { streamBox.finish() }

        let fake = FakeNotificationCenterClient()
        let presenter = MumboNotificationPresenter(center: fake)
        var beforeActivateCalls = 0
        presenter.bind(to: store) {
            beforeActivateCalls += 1
        }
        XCTAssertEqual(fake.delegateSetCount, 1)

        let bookmark = MumboServerBookmark(name: "Local", baseURLString: "https://example.test", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: true)
        store.setActiveJoinToken("tok")
        store.preferences.notificationsEnabled = true
        store.preferences.notificationPreferences.hideMessageText = true
        store.setFocusedChannel("root")
        try? await Task.sleep(nanoseconds: 120_000_000)

        let secretBody = "ultra-private-never-shown-or-logged"
        streamBox.yield(MumboServerEvent(
            id: 1,
            type: "message_created",
            channelID: "dev",
            message: MumboMessage(
                id: "m-hidden",
                seq: 1,
                clientMsgID: "c-hidden",
                scope: .channel,
                channelID: "dev",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice \(secretBody)",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:30:00Z"
            )
        ))

        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(fake.addedRequests.count, 1)
        XCTAssertEqual(fake.addedRequests.first?.title, "Bob")
        XCTAssertEqual(fake.addedRequests.first?.subtitle, "#Dev")
        XCTAssertEqual(fake.addedRequests.first?.body, "")
        XCTAssertEqual(fake.badgeUpdates.last, 1)

        let userInfo = fake.addedRequests.first?.userInfo ?? [:]
        XCTAssertTrue(presenter.handleNotificationResponse(userInfo: userInfo))
        XCTAssertEqual(beforeActivateCalls, 1)
        XCTAssertEqual(store.consumePendingNotificationDestination(), .channel(channelID: "dev"))

        // Opening the channel clears its delivered notifications and resets badge to 0
        store.setFocusedChannel("dev")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(fake.deliveredByID.isEmpty)
        XCTAssertEqual(fake.badgeUpdates.last, 0)

        let diagDump = MumboDiagnosticsLogBuffer.shared.entries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(diagDump.contains(secretBody))
    }
}
