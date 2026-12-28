import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

private actor WelcomeStatusProbeGate {
    private var continuations: [URL: CheckedContinuation<MumboStatusProbeResult, Error>] = [:]
    private var cancelledURLs: [URL] = []

    func wait(for url: URL) async throws -> MumboStatusProbeResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuations[url] = continuation
            }
        } onCancel: {
            Task { await self.cancel(url: url) }
        }
    }

    func resolve(url: URL, with result: MumboStatusProbeResult) {
        continuations.removeValue(forKey: url)?.resume(returning: result)
    }

    func cancel(url: URL) {
        cancelledURLs.append(url)
        continuations.removeValue(forKey: url)?.resume(throwing: CancellationError())
    }

    func hasContinuation(for url: URL) -> Bool {
        continuations[url] != nil
    }

    func didCancel(_ url: URL) -> Bool {
        cancelledURLs.contains(url)
    }
}

private actor ProbeCallRecorder {
    private(set) var urls: [URL] = []

    func record(_ url: URL) {
        urls.append(url)
    }

    func count() -> Int {
        urls.count
    }

    func reset() {
        urls.removeAll()
    }
}

final class WelcomeServerUserCountTests: XCTestCase {
    private static func makeStatus(activeUsers: Int?, maxUsers: Int?) -> MumboPublicStatus {
        MumboPublicStatus(
            status: "ok",
            version: "1.0.0",
            channelCount: 4,
            activeUsers: activeUsers,
            maxUsers: maxUsers,
            allowAnonymous: true,
            serverTime: "2026-12-28T09:00:00Z"
        )
    }

    @MainActor
    private static func makeStore(
        bookmarks: [MumboServerBookmark] = [],
        recentServers: [MumboRecentServer] = []
    ) throws -> (MumboSessionStore, MockVoiceTransport) {
        let suiteName = "mumbo.welcome.usercount.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let bookmarksKey = "test.bookmarks.\(UUID().uuidString)"
        let recentsKey = "test.recents.\(UUID().uuidString)"
        let restoreKey = "test.restore.\(UUID().uuidString)"
        defaults.set(try JSONEncoder().encode(bookmarks), forKey: bookmarksKey)
        defaults.set(try JSONEncoder().encode(recentServers), forKey: recentsKey)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            bookmarksStorageKey: bookmarksKey,
            recentServersStorageKey: recentsKey,
            sessionRestoreStorageKey: restoreKey
        )
        return (store, transport)
    }

    private static func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await predicate()
    }

    func testFormattedOnlineUsersBadgeAndAccessibilityLabel() {
        let nilBoth = Self.makeStatus(activeUsers: nil, maxUsers: nil)
        XCTAssertNil(nilBoth.formattedOnlineUsersBadge)
        XCTAssertNil(nilBoth.formattedOnlineUsersAccessibilityLabel)
        XCTAssertFalse(nilBoth.isFull)
        XCTAssertNil(ServerStatusLocalization.localizedOnlineUsersAccessibilityLabel(for: nilBoth))

        let nilActiveWithMax = Self.makeStatus(activeUsers: nil, maxUsers: 32)
        XCTAssertNil(nilActiveWithMax.formattedOnlineUsersBadge)
        XCTAssertNil(nilActiveWithMax.formattedOnlineUsersAccessibilityLabel)
        XCTAssertFalse(nilActiveWithMax.isFull)

        let zeroUnlimitedNil = Self.makeStatus(activeUsers: 0, maxUsers: nil)
        XCTAssertEqual(zeroUnlimitedNil.formattedOnlineUsersBadge, "0")
        XCTAssertEqual(zeroUnlimitedNil.formattedOnlineUsersAccessibilityLabel, "0 online")
        XCTAssertFalse(zeroUnlimitedNil.isFull)

        let zeroUnlimitedZero = Self.makeStatus(activeUsers: 0, maxUsers: 0)
        XCTAssertEqual(zeroUnlimitedZero.formattedOnlineUsersBadge, "0")
        XCTAssertEqual(zeroUnlimitedZero.formattedOnlineUsersAccessibilityLabel, "0 online")
        XCTAssertFalse(zeroUnlimitedZero.isFull)

        let zeroWithMax = Self.makeStatus(activeUsers: 0, maxUsers: 16)
        XCTAssertEqual(zeroWithMax.formattedOnlineUsersBadge, "0/16")
        XCTAssertEqual(zeroWithMax.formattedOnlineUsersAccessibilityLabel, "0 of 16 online")
        XCTAssertFalse(zeroWithMax.isFull)

        let oneOnline = Self.makeStatus(activeUsers: 1, maxUsers: nil)
        XCTAssertEqual(oneOnline.formattedOnlineUsersBadge, "1")
        XCTAssertEqual(oneOnline.formattedOnlineUsersAccessibilityLabel, "1 online")
        XCTAssertFalse(oneOnline.isFull)

        let manyUnlimited = Self.makeStatus(activeUsers: 12, maxUsers: 0)
        XCTAssertEqual(manyUnlimited.formattedOnlineUsersBadge, "12")
        XCTAssertEqual(manyUnlimited.formattedOnlineUsersAccessibilityLabel, "12 online")
        XCTAssertFalse(manyUnlimited.isFull)

        let underCapacity = Self.makeStatus(activeUsers: 5, maxUsers: 16)
        XCTAssertEqual(underCapacity.formattedOnlineUsersBadge, "5/16")
        XCTAssertEqual(underCapacity.formattedOnlineUsersAccessibilityLabel, "5 of 16 online")
        XCTAssertFalse(underCapacity.isFull)

        let exactCapacity = Self.makeStatus(activeUsers: 16, maxUsers: 16)
        XCTAssertEqual(exactCapacity.formattedOnlineUsersBadge, "16/16")
        XCTAssertEqual(exactCapacity.formattedOnlineUsersAccessibilityLabel, "16 of 16 online")
        XCTAssertTrue(exactCapacity.isFull)

        let overCapacity = Self.makeStatus(activeUsers: 19, maxUsers: 16)
        XCTAssertEqual(overCapacity.formattedOnlineUsersBadge, "19/16")
        XCTAssertEqual(overCapacity.formattedOnlineUsersAccessibilityLabel, "19 of 16 online")
        XCTAssertTrue(overCapacity.isFull)
    }

    @MainActor
    func testRecentAndBookmarkKeysNeverCollideEvenWithMatchingUUIDString() async {
        let sharedID = UUID()
        let bookmark = MumboServerBookmark(
            id: sharedID,
            name: "Bookmark Server",
            baseURLString: "https://bookmark.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let recent = MumboRecentServer(
            id: sharedID.uuidString,
            name: "Recent Server",
            baseURLString: "https://recent.example.org",
            identity: "alice",
            displayName: "Alice"
        )

        let bookmarkKey = FavouriteServerProbeViewModel.bookmarkProbeKey(for: bookmark.id)
        let recentKey1 = FavouriteServerProbeViewModel.recentProbeKey(for: recent)
        let recentKey2 = FavouriteServerProbeViewModel.recentProbeKey(for: recent)
        XCTAssertEqual(recentKey1, recentKey2)
        XCTAssertNotEqual(bookmarkKey, recentKey1)
        XCTAssertNotEqual(bookmark.id.uuidString, recentKey1)

        let model = FavouriteServerProbeViewModel { url in
            if url.host == "bookmark.example.org" {
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 4, maxUsers: 32), rttMs: 11)
            }
            return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 9, maxUsers: 16), rttMs: 22)
        }

        model.probeAll(bookmarks: [bookmark], recentServers: [recent])
        let settled = await Self.waitUntil {
            model.resultsByID[bookmark.id] != nil && model.probeResult(for: recent) != nil
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(model.resultsByID[bookmark.id]?.status.formattedOnlineUsersBadge, "4/32")
        XCTAssertEqual(model.probeResult(for: recent)?.status.formattedOnlineUsersBadge, "9/16")
        XCTAssertEqual(model.resultsByID.count, 1)
        XCTAssertEqual(model.recentResultsByID.count, 1)
    }

    @MainActor
    func testProbeAllDeduplicatesNormalizedEndpointsAndStripsQuery() async {
        let recorder = ProbeCallRecorder()
        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://Demo.Example.Org:443/?token=should-strip",
            identity: "alice",
            displayName: "Alice"
        )
        let recentOne = MumboRecentServer(
            name: "Demo",
            baseURLString: "https://demo.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let recentTwo = MumboRecentServer(
            name: "Demo",
            baseURLString: "https://DEMO.example.org/",
            identity: "bob",
            displayName: "Bob"
        )

        let model = FavouriteServerProbeViewModel { url in
            await recorder.record(url)
            return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 7, maxUsers: 64), rttMs: 14)
        }

        model.probeAll(bookmarks: [bookmark], recentServers: [recentOne, recentTwo])
        let settled = await Self.waitUntil {
            model.resultsByID[bookmark.id] != nil
                && model.probeResult(for: recentOne) != nil
                && model.probeResult(for: recentTwo) != nil
        }
        XCTAssertTrue(settled)

        let calls = await recorder.urls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.absoluteString, "https://demo.example.org")
        XCTAssertNil(calls.first?.query)
        XCTAssertEqual(model.resultsByID[bookmark.id]?.rttMs, 14)
        XCTAssertEqual(model.probeResult(for: recentOne)?.status.formattedOnlineUsersBadge, "7/64")
        XCTAssertEqual(model.probeResult(for: recentTwo)?.status.formattedOnlineUsersBadge, "7/64")
    }

    @MainActor
    func testQuickConnectStatusSuccessAndURLChangeClearsStaleStatus() async throws {
        let (store, transport) = try Self.makeStore()
        let recorder = ProbeCallRecorder()
        let state = WelcomeHubState(
            quickStatusProbeHandler: { url in
                await recorder.record(url)
                if url.host == "private.example.invalid" {
                    return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: nil, maxUsers: nil), rttMs: 19)
                }
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 8, maxUsers: 64), rttMs: 12)
            },
            quickHealthFallbackHandler: { _ in
                XCTFail("Fallback should not be called on 200 status response")
                return nil
            }
        )

        state.quickURLString = "https://demo.example.org/"
        state.checkLatency(using: store)
        let firstSettled = await Self.waitUntil {
            !state.isPinging && state.quickLatencyMs == 12
        }
        XCTAssertTrue(firstSettled)
        XCTAssertEqual(state.quickPublicStatus?.formattedOnlineUsersBadge, "8/64")
        XCTAssertFalse(state.pingFailed)
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
        XCTAssertEqual(transport.connectionState, .disconnected)

        // Changing to a different canonical URL clears stale count & RTT immediately.
        state.quickURLString = "https://private.example.invalid"
        XCTAssertNil(state.quickPublicStatus)
        XCTAssertNil(state.quickLatencyMs)
        XCTAssertFalse(state.pingFailed)

        state.checkLatency(using: store)
        let secondSettled = await Self.waitUntil {
            !state.isPinging && state.quickLatencyMs == 19
        }
        XCTAssertTrue(secondSettled)
        XCTAssertNotNil(state.quickPublicStatus)
        XCTAssertNil(state.quickPublicStatus?.formattedOnlineUsersBadge)
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
    }

    @MainActor
    func testQuickConnectFallsBackToHealthzOnlyOnHTTP404() async throws {
        let (store, _) = try Self.makeStore()
        let fallbackRecorder = ProbeCallRecorder()

        let state404 = WelcomeHubState(
            quickStatusProbeHandler: { _ in
                throw MumboAPIError.httpError(statusCode: 404, code: "not_found", message: "Not Found")
            },
            quickHealthFallbackHandler: { url in
                await fallbackRecorder.record(url)
                return 27
            }
        )
        state404.quickURLString = "https://legacy.example.invalid"
        state404.checkLatency(using: store)
        let fallbackSettled = await Self.waitUntil {
            !state404.isPinging && state404.quickLatencyMs == 27
        }
        XCTAssertTrue(fallbackSettled)
        XCTAssertNil(state404.quickPublicStatus)
        XCTAssertFalse(state404.pingFailed)
        let fallbackCount404 = await fallbackRecorder.count()
        XCTAssertEqual(fallbackCount404, 1)

        // Non-404 HTTP error must NOT fall back to /healthz and must clear stale status.
        let fallback500Recorder = ProbeCallRecorder()
        let state500 = WelcomeHubState(
            quickStatusProbeHandler: { _ in
                throw MumboAPIError.httpError(statusCode: 500, code: "internal", message: "Server Error")
            },
            quickHealthFallbackHandler: { url in
                await fallback500Recorder.record(url)
                return 10
            }
        )
        state500.quickURLString = "https://error.example.invalid"
        state500.checkLatency(using: store)
        let errorSettled = await Self.waitUntil {
            !state500.isPinging && state500.pingFailed
        }
        XCTAssertTrue(errorSettled)
        XCTAssertNil(state500.quickPublicStatus)
        XCTAssertNil(state500.quickLatencyMs)
        let fallbackCount500 = await fallback500Recorder.count()
        XCTAssertEqual(fallbackCount500, 0)
    }

    @MainActor
    func testQuickConnectGuardsAgainstLateOutOfOrderResponses() async throws {
        let (store, _) = try Self.makeStore()
        let gate = WelcomeStatusProbeGate()
        let oldURL = URL(string: "https://old.example.org")!
        let newURL = URL(string: "https://new.example.org")!

        let state = WelcomeHubState(
            quickStatusProbeHandler: { url in
                try await gate.wait(for: url)
            }
        )

        state.quickURLString = oldURL.absoluteString
        state.checkLatency(using: store)
        let oldStarted = await Self.waitUntil { await gate.hasContinuation(for: oldURL) }
        XCTAssertTrue(oldStarted)

        state.quickURLString = newURL.absoluteString
        let oldCancelled = await Self.waitUntil { await gate.didCancel(oldURL) }
        XCTAssertTrue(oldCancelled)

        state.checkLatency(using: store)
        let newStarted = await Self.waitUntil { await gate.hasContinuation(for: newURL) }
        XCTAssertTrue(newStarted)

        await gate.resolve(
            url: newURL,
            with: MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 6, maxUsers: 24), rttMs: 18)
        )
        let newSettled = await Self.waitUntil {
            !state.isPinging && state.quickLatencyMs == 18
        }
        XCTAssertTrue(newSettled)

        // Late response from old URL must be discarded.
        await gate.resolve(
            url: oldURL,
            with: MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 99, maxUsers: 100), rttMs: 999)
        )
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(state.quickLatencyMs, 18)
        XCTAssertEqual(state.quickPublicStatus?.formattedOnlineUsersBadge, "6/24")
    }

    @MainActor
    func testAutoRefreshLifecycleGatingAndDefaultCadence() async throws {
        XCTAssertEqual(WelcomeHubState.defaultAutoRefreshInterval, .seconds(30))

        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://demo.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let recent = MumboRecentServer(
            name: "Demo Duplicate",
            baseURLString: "https://DEMO.example.org:443/",
            identity: "bob",
            displayName: "Bob"
        )
        let (store, transport) = try Self.makeStore(bookmarks: [bookmark], recentServers: [recent])
        let recorder = ProbeCallRecorder()

        let probeModel = FavouriteServerProbeViewModel { url in
            await recorder.record(url)
            return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 2, maxUsers: 10), rttMs: 15)
        }
        let state = WelcomeHubState(
            probeModel: probeModel,
            autoRefreshInterval: .milliseconds(80)
        )

        // Appear on sidebar starts immediate probe (deduplicated -> 1 call) + periodic timer.
        state.surfaceDidAppear("sidebar", store: store, isSceneActive: true)
        XCTAssertTrue(state.isAutoRefreshActive)
        let initialSettled = await Self.waitUntil { await recorder.count() == 1 }
        XCTAssertTrue(initialSettled)

        // Second split-view surface appearing must not double-probe.
        state.surfaceDidAppear("detail", store: store, isSceneActive: true)
        try await Task.sleep(for: .milliseconds(10))
        let afterDetailCount = await recorder.count()
        XCTAssertEqual(afterDetailCount, 1)

        // Periodic refresh ticks while active, visible, and disconnected.
        let periodicTicked = await Self.waitUntil { await recorder.count() >= 2 }
        XCTAssertTrue(periodicTicked)

        // Backgrounding cancels periodic refresh cleanly.
        state.scenePhaseDidChange(to: false, store: store)
        XCTAssertFalse(state.isAutoRefreshActive)
        let countAtBackground = await recorder.count()
        try await Task.sleep(for: .milliseconds(160))
        let countWhileBackground = await recorder.count()
        XCTAssertEqual(countWhileBackground, countAtBackground)

        // Returning to foreground resumes auto-refresh and triggers a refresh.
        state.scenePhaseDidChange(to: true, store: store)
        XCTAssertTrue(state.isAutoRefreshActive)
        let countAfterResume = await Self.waitUntil { await recorder.count() > countAtBackground }
        XCTAssertTrue(countAfterResume)

        // Connecting stops auto-refresh and cancels in-flight probes.
        state.connectionLoadingDidChange(true, store: store)
        XCTAssertFalse(state.isAutoRefreshActive)
        XCTAssertEqual(state.probeModel.activeTaskCount(), 0)
        let countAtConnecting = await recorder.count()
        try await Task.sleep(for: .milliseconds(160))
        let countWhileConnecting = await recorder.count()
        XCTAssertEqual(countWhileConnecting, countAtConnecting)

        // Clearing loading while visible resumes auto-refresh.
        state.connectionLoadingDidChange(false, store: store)
        XCTAssertTrue(state.isAutoRefreshActive)

        // Collapsing sidebar keeps auto-refresh alive while detail remains visible.
        state.surfaceDidDisappear("sidebar")
        XCTAssertTrue(state.isAutoRefreshActive)

        // Disappearing final surface strictly cancels auto-refresh and tasks.
        state.surfaceDidDisappear("detail")
        XCTAssertFalse(state.isAutoRefreshActive)
        XCTAssertEqual(state.probeModel.activeTaskCount(), 0)

        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
        XCTAssertEqual(transport.connectionState, .disconnected)
    }

    @MainActor
    func testFavouriteRowAndWelcomePillSmoke() {
        let bookmark = MumboServerBookmark(
            name: "Studio",
            baseURLString: "https://studio.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let fullStatus = Self.makeStatus(activeUsers: 16, maxUsers: 16)
        let hiddenStatus = Self.makeStatus(activeUsers: nil, maxUsers: nil)

        let row = FavouriteServerRowView(
            bookmark: bookmark,
            latencyMs: 12,
            pingFailed: false,
            publicStatus: fullStatus,
            onConnect: {},
            onEdit: {},
            onDelete: {}
        )
        let pillFull = ServerOnlineUsersPill(status: fullStatus, showCapsuleBackground: true)
        let pillHidden = ServerOnlineUsersPill(status: hiddenStatus, showCapsuleBackground: true)

        XCTAssertNotNil(ImageRenderer(content: row.frame(width: 480)).cgImage)
        XCTAssertNotNil(ImageRenderer(content: pillFull.padding(4)).cgImage)
        XCTAssertNotNil(pillHidden.body)
    }
}
