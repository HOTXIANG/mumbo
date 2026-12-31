import CoreGraphics
import Foundation
import MumboCore
import XCTest
@testable import MumboUI
#if os(iOS)
import UIKit
#endif

/// Offline checks for the iOS / iPadOS chrome and chat parity rules (#702).
final class AdaptiveWorkspaceParityTests: XCTestCase {
    // MARK: - Split view

    func testRegularWidthKeepsSplitViewAcrossLogout() {
        for page in [MumboWorkspacePage.audioMixer, .channels] {
            for connected in [true, false] {
                XCTAssertEqual(
                    MumboAdaptiveWorkspaceLayout.root(isConnected: connected, isRegularWidth: true, activePage: page),
                    .splitView
                )
            }
        }
    }

    func testCompactWidthShowsWelcomeUntilConnected() {
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: false, isRegularWidth: false, activePage: .channels),
            .compactWelcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: false, isRegularWidth: false, activePage: .audioMixer),
            .audioMixer
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: true, isRegularWidth: false, activePage: .channels),
            .compactConnected
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: true, isRegularWidth: false, activePage: .audioMixer),
            .audioMixer
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: true, isRegularWidth: true, activePage: .audioMixer),
            .splitView
        )
    }

    // MARK: - Compact tab router & badge semantics

    func testCompactTabRouterTransitions() {
        XCTAssertEqual(MumboCompactWorkspaceTab.allCases, [.channels, .messages])
        XCTAssertEqual(MumboCompactTabRouter.tabForOpenDirectMessage(), .messages)
        XCTAssertEqual(MumboCompactTabRouter.tabForWatchLive(), .messages)
        XCTAssertEqual(
            MumboCompactTabRouter.tabForNotificationDestination(.channel(channelID: "root")),
            .messages
        )
        XCTAssertEqual(
            MumboCompactTabRouter.tabForNotificationDestination(
                .directMessage(peerIdentity: "bob", displayName: "Bob")
            ),
            .messages
        )
        XCTAssertEqual(MumboCompactTabRouter.tabForChannelSelection(currentTab: .channels), .channels)
        XCTAssertEqual(MumboCompactTabRouter.tabForChannelSelection(currentTab: .messages), .messages)
        XCTAssertEqual(MumboCompactTabRouter.tabOnDisconnect(), .channels)
        XCTAssertEqual(MumboCompactTabRouter.tabOnAudioMixerBack(), .channels)
    }

    func testCompactMessagesBadgeFormattingAndCappedPolicyParity() {
        XCTAssertNil(MumboCompactTabRouter.messagesBadgeText(for: -5))
        XCTAssertNil(MumboCompactTabRouter.messagesBadgeText(for: 0))
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: 1), "1")
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: 42), "42")
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: 99), "99")
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: 100), "99+")
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: 250), "99+")
        // Preserve MumboDirectMessagePolicy.cappedBadgeText(for: 0) == "0".
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 0), "0")
    }

    func testConversationSurfaceVisibilityMatrix() {
        XCTAssertTrue(
            MumboCompactTabRouter.isConversationSurfaceVisible(
                isRegularWidth: true, isConnected: true, activePage: .channels, compactTab: .channels
            )
        )
        XCTAssertFalse(
            MumboCompactTabRouter.isConversationSurfaceVisible(
                isRegularWidth: true, isConnected: true, activePage: .audioMixer, compactTab: .messages
            )
        )
        XCTAssertFalse(
            MumboCompactTabRouter.isConversationSurfaceVisible(
                isRegularWidth: false, isConnected: true, activePage: .channels, compactTab: .channels
            )
        )
        XCTAssertTrue(
            MumboCompactTabRouter.isConversationSurfaceVisible(
                isRegularWidth: false, isConnected: true, activePage: .channels, compactTab: .messages
            )
        )
        XCTAssertFalse(
            MumboCompactTabRouter.isConversationSurfaceVisible(
                isRegularWidth: false, isConnected: true, activePage: .audioMixer, compactTab: .messages
            )
        )
    }

    // MARK: - Conversation surface visibility unread gating

    private final class ParityStreamBox: @unchecked Sendable {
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

    private final class ParityStubURLProtocol: URLProtocol, @unchecked Sendable {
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
    private func makeConnectedParityStore(
        streamBox: ParityStreamBox
    ) async -> (MumboSessionStore, String) {
        let suite = "com.mumbo.adaptive-parity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        ParityStubURLProtocol.lock.withLock {
            ParityStubURLProtocol.handler = { request in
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
        config.protocolClasses = [ParityStubURLProtocol.self]
        let session = URLSession(configuration: config)
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: prefs,
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, _ in
                AsyncThrowingStream { continuation in streamBox.set(continuation) }
            },
            apiClientFactory: { baseURL in
                MumboAPIClient(baseURL: baseURL, session: session)
            }
        )
        let bookmark = MumboServerBookmark(
            name: "Local",
            baseURLString: "https://example.test",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        store.setActiveJoinToken("test-token")
        try? await Task.sleep(nanoseconds: 120_000_000)
        return (store, suite)
    }

    @MainActor
    func testConversationSurfaceVisibilityGatesUnreadAutoClearAndBadgeTotals() async {
        let streamBox = ParityStreamBox()
        let (store, suite) = await makeConnectedParityStore(streamBox: streamBox)
        defer {
            streamBox.finish()
            ParityStubURLProtocol.lock.withLock { ParityStubURLProtocol.handler = nil }
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        store.preferences.notificationsEnabled = true
        store.preferences.notificationPreferences.chatMention = true
        store.preferences.notificationPreferences.directMessage = true
        store.setApplicationActive(true)
        store.setFocusedChannel("root")
        XCTAssertTrue(store.isConversationSurfaceVisible)
        XCTAssertTrue(store.isChannelFocusedForNotifications("root"))
        XCTAssertTrue(store.isFocusedChannelEligibleForAutoRead("root"))

        var mentionEvents: [String] = []
        var dmEvents: [String] = []
        store.onMentionNotification = { _, ch in mentionEvents.append(ch) }
        store.onDirectMessageNotification = { _, peer in dmEvents.append(peer) }

        // Hide the conversation surface (e.g., user is on compact Channels tab).
        store.setConversationSurfaceVisible(false)
        XCTAssertTrue(store.isApplicationActive)
        XCTAssertFalse(store.isConversationSurfaceVisible)
        XCTAssertFalse(store.isChannelFocusedForNotifications("root"))
        XCTAssertFalse(store.isFocusedChannelEligibleForAutoRead("root"))

        // Incoming non-mention message in focused channel counts toward totalUnreadCount, not totalUnreadBadgeCount.
        streamBox.yield(MumboServerEvent(
            id: 21,
            type: "message_created",
            channelID: "root",
            message: MumboMessage(
                id: "m-plain-hidden",
                seq: 1,
                clientMsgID: "c-plain-hidden",
                scope: .channel,
                channelID: "root",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "hello channel",
                format: .plain,
                createdAt: "2026-12-27T01:00:00Z"
            )
        ))
        // Incoming mention in focused channel still notifies and increments both totals while hidden.
        streamBox.yield(MumboServerEvent(
            id: 22,
            type: "message_created",
            channelID: "root",
            message: MumboMessage(
                id: "m-mention-hidden",
                seq: 2,
                clientMsgID: "c-mention-hidden",
                scope: .channel,
                channelID: "root",
                senderIdentity: "bob",
                senderDisplayName: "Bob",
                body: "@alice ping",
                format: .plain,
                mentionIdentities: ["alice"],
                createdAt: "2026-12-27T01:00:01Z"
            )
        ))
        // Incoming DM while hidden increments both totals and notifies.
        streamBox.yield(MumboServerEvent(
            id: 23,
            type: "direct_message_created",
            message: MumboMessage(
                id: "dm-hidden",
                seq: 1,
                clientMsgID: "c-dm-hidden",
                scope: .direct,
                senderIdentity: "maya",
                senderDisplayName: "Maya",
                recipientIdentity: "alice",
                body: "dm while on channels",
                format: .plain,
                createdAt: "2026-12-27T01:00:02Z"
            )
        ))
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(mentionEvents, ["root"])
        XCTAssertEqual(dmEvents, ["maya"])
        XCTAssertEqual(store.unreadCount(forChannel: "root"), 2)
        XCTAssertEqual(store.unreadCount(forDirectPeer: "maya"), 1)
        XCTAssertEqual(store.totalUnreadCount, 3)
        XCTAssertEqual(store.totalUnreadBadgeCount, 2)
        XCTAssertEqual(MumboCompactTabRouter.messagesBadgeText(for: store.totalUnreadCount), "3")
        XCTAssertFalse(store.reportLatestReadForFocusedConversationIfEligible())
        XCTAssertEqual(store.unreadCount(forChannel: "root"), 2)

        // Focusing a DM while hidden must still report false for eligibility and keep DM unread intact.
        store.setFocusedDirectPeer("maya")
        XCTAssertFalse(store.isDirectPeerFocusedForNotifications("maya"))
        XCTAssertFalse(store.isFocusedDirectPeerEligibleForAutoRead("maya"))
        XCTAssertEqual(store.unreadCount(forDirectPeer: "maya"), 1)

        // Returning the conversation surface clears the focused DM only, leaving channel unreads intact.
        store.setConversationSurfaceVisible(true)
        XCTAssertTrue(store.isDirectPeerFocusedForNotifications("maya"))
        XCTAssertTrue(store.isFocusedDirectPeerEligibleForAutoRead("maya"))
        XCTAssertEqual(store.unreadCount(forDirectPeer: "maya"), 0)
        XCTAssertEqual(store.unreadCount(forChannel: "root"), 2)
        XCTAssertEqual(store.totalUnreadCount, 2)
        XCTAssertEqual(store.totalUnreadBadgeCount, 1)

        // Clearing DM focus while visible clears the underlying focused channel unreads.
        store.setFocusedDirectPeer(nil)
        XCTAssertEqual(store.unreadCount(forChannel: "root"), 0)
        XCTAssertEqual(store.totalUnreadCount, 0)
        XCTAssertEqual(store.totalUnreadBadgeCount, 0)
        XCTAssertNil(MumboCompactTabRouter.messagesBadgeText(for: store.totalUnreadCount))

        // Session reset restores isConversationSurfaceVisible to true.
        store.setConversationSurfaceVisible(false)
        await store.disconnectFromServer()
        XCTAssertTrue(store.isConversationSurfaceVisible)
    }

    func testDetailColumnContent() {
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: true, activePage: .channels), .conversation)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: false, activePage: .channels), .welcome)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: true, activePage: .audioMixer), .audioMixer)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: false, activePage: .audioMixer), .audioMixer)
    }

    func testDetailToolbarSuppressesWelcomeButtonsOverDisconnectedAudioMixer() {
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: true, activePage: .channels),
            .welcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: true, activePage: .audioMixer),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: false, activePage: .channels),
            .welcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: false, activePage: .audioMixer),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: true, activePage: .channels),
            .audioControls
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: true, activePage: .audioMixer),
            .audioControls
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: false, activePage: .channels),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: false, activePage: .audioMixer),
            .none
        )
    }

    // MARK: - Toolbar pill

    func testAudioPillFollowsTheVisibleColumnAndStaysConcentric() {
        XCTAssertEqual(MumboMacToolbarLayout.hostColumn(isRegularWidth: true), .detail)
        XCTAssertEqual(MumboMacToolbarLayout.hostColumn(isRegularWidth: false), .sidebar)
        XCTAssertEqual(MumboMacToolbarLayout.pillHeight, 36)
        XCTAssertEqual(MumboMacToolbarLayout.pillRadius, MumboMacToolbarLayout.pillHeight / 2)
        XCTAssertEqual(MumboMacToolbarLayout.buttonSlotWidth, MumboMacToolbarLayout.pillHeight)
    }

    // MARK: - Sidebar search

    func testSearchPullCooldownRejectsRapidToggles() {
        XCTAssertFalse(SidebarSearchState.allowsTransition(now: 10.27, lastTransition: 10))
        XCTAssertTrue(SidebarSearchState.allowsTransition(now: 10.5, lastTransition: 10))
    }

    // MARK: - Hover timestamp

    func testHoverTimestampYieldsToSwipeReveal() {
        XCTAssertTrue(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: true, swipeRevealProgress: 0))
        XCTAssertFalse(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: true, swipeRevealProgress: 0.05))
        XCTAssertFalse(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: false, swipeRevealProgress: 0))
        XCTAssertEqual(MessageHoverTimestampPolicy.dwellNanoseconds, 80_000_000)
        XCTAssertEqual(MessageHoverTimestampPolicy.hoveredBubbleWidthFraction, 0.90)
    }

    func testHoverTimestampClearsPendingAndActiveStateOnDisappear() {
        let rowA = UUID()
        let rowB = UUID()

        let pendingCleared = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowB,
            pendingID: rowA,
            disappearingID: rowA
        )
        XCTAssertEqual(pendingCleared.hoveredID, rowB)
        XCTAssertNil(pendingCleared.pendingID)
        XCTAssertTrue(pendingCleared.cancelTask)

        let activeCleared = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowA,
            pendingID: rowB,
            disappearingID: rowA
        )
        XCTAssertNil(activeCleared.hoveredID)
        XCTAssertEqual(activeCleared.pendingID, rowB)
        XCTAssertFalse(activeCleared.cancelTask)

        let untouched = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowB,
            pendingID: rowB,
            disappearingID: rowA
        )
        XCTAssertEqual(untouched.hoveredID, rowB)
        XCTAssertEqual(untouched.pendingID, rowB)
        XCTAssertFalse(untouched.cancelTask)
    }

    // MARK: - Stable row heights

    @MainActor
    func testPhotoStackPresentationSurvivesRowRecycling() {
        let cache = MumboPhotoStackPresentationCache(maxEntries: 2)
        cache.record(IMessagePhotoStackState(count: 3, initialIndex: 2, initialMode: .grid), for: ["a", "b", "c"])
        XCTAssertEqual(cache.state(for: ["a", "b", "c"])?.mode, .grid)
        XCTAssertEqual(cache.state(for: ["a", "b", "c"])?.activeIndex, 2)
        XCTAssertNil(cache.state(for: ["a", "b"]))

        cache.record(IMessagePhotoStackState(count: 1), for: ["single"])
        XCTAssertNil(cache.state(for: ["single"]))

        cache.record(IMessagePhotoStackState(count: 2), for: ["d", "e"])
        cache.record(IMessagePhotoStackState(count: 2), for: ["f", "g"])
        XCTAssertNil(cache.state(for: ["a", "b", "c"]))

        cache.clearAll()
        XCTAssertNil(cache.state(for: ["f", "g"]))
    }

    #if os(iOS)
    @MainActor
    func testDimensionCacheSurvivesMemoryWarning() async throws {
        let cache = MumboAttachmentDimensionCache(maxEntries: 2)
        cache.record(CGSize(width: 100, height: 80), for: "a")
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(cache.size(for: "a"), CGSize(width: 100, height: 80))
    }
    #endif

    // MARK: - Quick Look transition

    func testSingleImageSourceFrameMatchesFittedPhoto() {
        let container = CGRect(x: 10, y: 20, width: 200, height: 200)
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(
                container: container,
                pixelSize: CGSize(width: 400, height: 200),
                fillsContainer: false
            ),
            CGRect(x: 10, y: 70, width: 200, height: 100)
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(
                container: container,
                pixelSize: CGSize(width: 400, height: 200),
                fillsContainer: true
            ),
            container
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(container: container, pixelSize: nil, fillsContainer: false),
            container
        )
    }

    func testFilledCardShowsCentredCrop() {
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.visibleCrop(
                imageSize: CGSize(width: 400, height: 200),
                cardSize: CGSize(width: 100, height: 100)
            ),
            CGRect(x: 100, y: 0, width: 200, height: 200)
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.visibleCrop(imageSize: CGSize(width: 400, height: 200), cardSize: .zero),
            CGRect(x: 0, y: 0, width: 400, height: 200)
        )
        XCTAssertFalse(
            MumboQuickLookTransitionGeometry.needsCrop(
                cropSize: CGSize(width: 199.9999999, height: 100),
                imageSize: CGSize(width: 200, height: 100)
            )
        )
        XCTAssertTrue(
            MumboQuickLookTransitionGeometry.needsCrop(
                cropSize: CGSize(width: 180, height: 100),
                imageSize: CGSize(width: 200, height: 100)
            )
        )
    }

    func testCapturedFrameIsOnlyUsedWhileTheWindowSizeIsUnchanged() {
        let live = CGRect(x: 1, y: 2, width: 30, height: 40)
        let captured = CGRect(x: 5, y: 6, width: 70, height: 80)
        let size = CGSize(width: 1024, height: 768)
        func container(live: CGRect, captured: CGRect?, windowSize: CGSize) -> CGRect? {
            MumboQuickLookTransitionGeometry.container(
                live: live,
                captured: captured,
                windowSize: windowSize,
                capturedWindowSize: size
            )
        }
        XCTAssertEqual(container(live: live, captured: captured, windowSize: size), live)
        XCTAssertEqual(container(live: .zero, captured: captured, windowSize: size), captured)
        XCTAssertNil(container(live: .zero, captured: captured, windowSize: CGSize(width: 507, height: 768)))
        XCTAssertNil(container(live: .zero, captured: nil, windowSize: size))
    }
}
