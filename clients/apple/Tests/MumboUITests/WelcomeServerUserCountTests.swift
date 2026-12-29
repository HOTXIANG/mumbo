import Combine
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
        XCTAssertEqual(WelcomeHubState.defaultHealthPingInterval, .seconds(1))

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

        let probeModel = FavouriteServerProbeViewModel(
            probeHandler: { url in
                await recorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 2, maxUsers: 10), rttMs: 15)
            },
            healthProbeHandler: { _ in
                MumboHealthProbeResult(rttMs: 14, isReusedConnection: true)
            }
        )
        let state = WelcomeHubState(
            probeModel: probeModel,
            quickHealthProbeHandler: { _ in
                MumboHealthProbeResult(rttMs: 14, isReusedConnection: true)
            },
            autoRefreshInterval: .milliseconds(80),
            healthPingInterval: .seconds(3600)
        )

        // Appear on sidebar starts immediate probe (deduplicated -> 1 call) + periodic timer.
        state.surfaceDidAppear("sidebar", store: store, isSceneActive: true)
        XCTAssertTrue(state.isAutoRefreshActive)
        XCTAssertTrue(state.isHealthPingActive)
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

        // Backgrounding cancels both periodic loops cleanly.
        state.scenePhaseDidChange(to: false, store: store)
        XCTAssertFalse(state.isAutoRefreshActive)
        XCTAssertFalse(state.isHealthPingActive)
        let countAtBackground = await recorder.count()
        try await Task.sleep(for: .milliseconds(160))
        let countWhileBackground = await recorder.count()
        XCTAssertEqual(countWhileBackground, countAtBackground)

        // Returning to foreground resumes both loops and triggers a refresh.
        state.scenePhaseDidChange(to: true, store: store)
        XCTAssertTrue(state.isAutoRefreshActive)
        XCTAssertTrue(state.isHealthPingActive)
        let countAfterResume = await Self.waitUntil { await recorder.count() > countAtBackground }
        XCTAssertTrue(countAfterResume)

        // Connecting stops both loops and cancels in-flight probes.
        state.connectionLoadingDidChange(true, store: store)
        XCTAssertFalse(state.isAutoRefreshActive)
        XCTAssertFalse(state.isHealthPingActive)
        XCTAssertEqual(state.probeModel.activeTaskCount(), 0)
        let countAtConnecting = await recorder.count()
        try await Task.sleep(for: .milliseconds(160))
        let countWhileConnecting = await recorder.count()
        XCTAssertEqual(countWhileConnecting, countAtConnecting)

        // Clearing loading while visible resumes both loops.
        state.connectionLoadingDidChange(false, store: store)
        XCTAssertTrue(state.isAutoRefreshActive)
        XCTAssertTrue(state.isHealthPingActive)

        // Collapsing sidebar keeps both loops alive while detail remains visible.
        state.surfaceDidDisappear("sidebar")
        XCTAssertTrue(state.isAutoRefreshActive)
        XCTAssertTrue(state.isHealthPingActive)

        // Disappearing final surface strictly cancels both loops and tasks.
        state.surfaceDidDisappear("detail")
        XCTAssertFalse(state.isAutoRefreshActive)
        XCTAssertFalse(state.isHealthPingActive)
        XCTAssertEqual(state.probeModel.activeTaskCount(), 0)

        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
        XCTAssertEqual(transport.connectionState, .disconnected)
    }

    private actor HealthConcurrencyRecorder {
        private var active = 0
        private(set) var maxConcurrent = 0
        private(set) var urls: [URL] = []
        private(set) var sawCancellation = false
        var delay: Duration = .zero
        var nextRTT = 10
        var shouldFail = false

        func setBehavior(delay: Duration = .zero, nextRTT: Int, shouldFail: Bool) {
            self.delay = delay
            self.nextRTT = nextRTT
            self.shouldFail = shouldFail
        }

        func probe(_ url: URL) async throws -> MumboHealthProbeResult {
            if Task.isCancelled {
                sawCancellation = true
                throw CancellationError()
            }
            active += 1
            if active > maxConcurrent { maxConcurrent = active }
            urls.append(url)
            let wait = delay
            let rtt = nextRTT
            let fail = shouldFail
            defer { active -= 1 }
            if wait > .zero {
                do {
                    try await Task.sleep(for: wait)
                } catch {
                    sawCancellation = true
                    throw error
                }
            }
            if Task.isCancelled {
                sawCancellation = true
                throw CancellationError()
            }
            if fail {
                throw URLError(.cannotConnectToHost)
            }
            return MumboHealthProbeResult(rttMs: rtt, isReusedConnection: true)
        }

        func count() -> Int { urls.count }
    }

    private actor HealthProbeGate {
        private var continuations: [URL: CheckedContinuation<MumboHealthProbeResult, Error>] = [:]
        private var cancelledURLs: [URL] = []
        private var enteredCancelledFlag: [URL: Bool] = [:]

        func wait(for url: URL) async throws -> MumboHealthProbeResult {
            enteredCancelledFlag[url] = Task.isCancelled
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    continuations[url] = continuation
                }
            } onCancel: {
                Task { await self.cancel(url: url) }
            }
        }

        func resolve(url: URL, with result: MumboHealthProbeResult) {
            continuations.removeValue(forKey: url)?.resume(returning: result)
        }

        func cancel(url: URL) {
            cancelledURLs.append(url)
            continuations.removeValue(forKey: url)?.resume(throwing: CancellationError())
        }

        func hasContinuation(for url: URL) -> Bool {
            continuations[url] != nil
        }

        func enteredCancelled(for url: URL) -> Bool? {
            enteredCancelledFlag[url]
        }

        func didCancel(_ url: URL) -> Bool {
            cancelledURLs.contains(url)
        }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return instant
        }
        func advance(by duration: Duration) {
            lock.lock()
            instant = instant + duration
            lock.unlock()
        }
    }

    @MainActor
    func testTwoTierHealthLoopIsSerialDeduplicatedPreservesStatusAndNeverFlickers() async throws {
        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://Demo.Example.Org:443/?token=strip",
            identity: "alice",
            displayName: "Alice"
        )
        let recent = MumboRecentServer(
            name: "Demo Recent",
            baseURLString: "https://demo.example.org/",
            identity: "bob",
            displayName: "Bob"
        )
        let (store, transport) = try Self.makeStore(bookmarks: [bookmark], recentServers: [recent])
        let healthRecorder = HealthConcurrencyRecorder()
        await healthRecorder.setBehavior(delay: .milliseconds(30), nextRTT: 21, shouldFail: false)
        let statusRecorder = ProbeCallRecorder()

        let probeModel = FavouriteServerProbeViewModel(
            probeHandler: { url in
                await statusRecorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 9, maxUsers: 64), rttMs: 12)
            },
            healthProbeHandler: { url in
                try await healthRecorder.probe(url)
            }
        )
        let state = WelcomeHubState(
            probeModel: probeModel,
            quickStatusProbeHandler: { url in
                await statusRecorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 9, maxUsers: 64), rttMs: 12)
            },
            quickHealthProbeHandler: { url in
                try await healthRecorder.probe(url)
            },
            autoRefreshInterval: .seconds(3600),
            healthPingInterval: .milliseconds(15)
        )
        // Quick Connect matches Bookmark and Recent after canonical normalization.
        state.quickURLString = "https://DEMO.example.org"
        state.surfaceDidAppear("sidebar", store: store, isSceneActive: true)

        let initialReady = await Self.waitUntil {
            probeModel.resultsByID[bookmark.id] != nil && probeModel.probeResult(for: recent) != nil
        }
        XCTAssertTrue(initialReady)

        // Observe flicker invariants across silent health ticks.
        var cancellables = Set<AnyCancellable>()
        var sawProbingID = false
        var sawRecentProbingID = false
        var sawIsPinging = false
        probeModel.$probingIDs
            .sink { if !$0.isEmpty { sawProbingID = true } }
            .store(in: &cancellables)
        probeModel.$recentProbingIDs
            .sink { if !$0.isEmpty { sawRecentProbingID = true } }
            .store(in: &cancellables)
        state.$isPinging
            .sink { if $0 { sawIsPinging = true } }
            .store(in: &cancellables)

        let ticked = await Self.waitUntil { await healthRecorder.count() >= 3 }
        XCTAssertTrue(ticked)
        let maxConcurrent = await healthRecorder.maxConcurrent
        XCTAssertEqual(maxConcurrent, 1, "Health loop must be strictly serial wait-after-complete")

        let healthURLs = await healthRecorder.urls
        XCTAssertTrue(healthURLs.allSatisfy { $0.absoluteString == "https://demo.example.org" })
        // Each tick must deduplicate Bookmark + Recent + Quick Connect into a single request.
        let statusCount = await statusRecorder.count()
        XCTAssertEqual(statusCount, 1, "Initial /api/v1/status must stay at 1 (never polled at 1 s)")
        XCTAssertEqual(probeModel.resultsByID[bookmark.id]?.rttMs, 21)
        XCTAssertEqual(probeModel.resultsByID[bookmark.id]?.status.formattedOnlineUsersBadge, "9/64")
        XCTAssertEqual(probeModel.probeResult(for: recent)?.rttMs, 21)
        XCTAssertEqual(probeModel.probeResult(for: recent)?.status.formattedOnlineUsersBadge, "9/64")
        XCTAssertEqual(state.quickLatencyMs, 21)
        XCTAssertFalse(sawProbingID, "Silent /healthz ticks must not insert into probingIDs")
        XCTAssertFalse(sawRecentProbingID, "Silent /healthz ticks must not insert into recentProbingIDs")
        XCTAssertFalse(sawIsPinging, "Silent /healthz ticks must not toggle isPinging")

        // Verify Quick Connect preserves quickPublicStatus across healthy silent ticks.
        state.checkLatency(using: store)
        let manualDone = await Self.waitUntil { !state.isPinging && state.quickPublicStatus != nil }
        XCTAssertTrue(manualDone)
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 33, shouldFail: false)
        sawIsPinging = false
        let updatedQuick = await Self.waitUntil { state.quickLatencyMs == 33 }
        XCTAssertTrue(updatedQuick)
        XCTAssertEqual(state.quickPublicStatus?.formattedOnlineUsersBadge, "9/64")
        XCTAssertFalse(sawIsPinging)
        let sawCancel = await healthRecorder.sawCancellation
        XCTAssertFalse(sawCancel, "Silent /healthz probes must not be cancelled eagerly on creation")

        state.surfaceDidDisappear("sidebar")
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
    }

    @MainActor
    func testCancelAllCancelsInFlightHealthProbeAndDiscardsLateResult() async throws {
        let gate = HealthProbeGate()
        let url = URL(string: "https://cancel-health.example.org")!
        let bookmark = MumboServerBookmark(
            name: "Cancel Health",
            baseURLString: url.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        let model = FavouriteServerProbeViewModel(
            healthProbeHandler: { target in
                try await gate.wait(for: target)
            }
        )

        let probeTask = Task {
            await model.probeHealthzAll(bookmarks: [bookmark])
        }
        let entered = await Self.waitUntil { await gate.hasContinuation(for: url) }
        XCTAssertTrue(entered)
        let enteredCancelled = await gate.enteredCancelled(for: url)
        XCTAssertEqual(enteredCancelled, false, "In-flight /healthz probe must start uncancelled")

        model.cancelAll()
        XCTAssertEqual(model.activeTaskCount(), 0)
        let cancelled = await Self.waitUntil { await gate.didCancel(url) }
        XCTAssertTrue(cancelled, "cancelAll() must cancel active /healthz probe")
        _ = await probeTask.value

        await gate.resolve(url: url, with: MumboHealthProbeResult(rttMs: 99, isReusedConnection: true))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(model.healthResultsByID[bookmark.id])
        XCTAssertNil(model.resultsByID[bookmark.id])
        XCTAssertFalse(model.failedIDs.contains(bookmark.id))
    }

    @MainActor
    func testStandaloneQuickConnectDeferredRecoveryAfterCooldown() async throws {
        let clock = MutableClock()
        let (store, _) = try Self.makeStore()
        let healthRecorder = HealthConcurrencyRecorder()
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 14, shouldFail: true)
        let statusRecorder = ProbeCallRecorder()

        let state = WelcomeHubState(
            quickStatusProbeHandler: { url in
                await statusRecorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 4, maxUsers: 16), rttMs: 14)
            },
            quickHealthProbeHandler: { url in
                try await healthRecorder.probe(url)
            },
            autoRefreshInterval: .seconds(3600),
            healthPingInterval: .milliseconds(15),
            recoveryCooldown: .seconds(5),
            nowProvider: { clock.now() }
        )
        state.quickURLString = "https://standalone-quick.example.org"
        state.surfaceDidAppear("compact", store: store, isSceneActive: true)

        // Initial tick fails -> Quick Connect marked unreachable.
        let failed = await Self.waitUntil { state.pingFailed }
        XCTAssertTrue(failed)

        // Recover at t=0 -> fires 1 recovery /api/v1/status and populates quickPublicStatus.
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 16, shouldFail: false)
        let recovered1 = await Self.waitUntil {
            !state.pingFailed && state.quickPublicStatus?.formattedOnlineUsersBadge == "4/16"
        }
        XCTAssertTrue(recovered1)
        let count1 = await statusRecorder.count()
        XCTAssertEqual(count1, 1)

        // Fail and recover again at t=+2s (< 5s cooldown) -> deferred, no duplicate status call.
        clock.advance(by: .seconds(2))
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 16, shouldFail: true)
        let failedAgain = await Self.waitUntil { state.pingFailed }
        XCTAssertTrue(failedAgain)
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 18, shouldFail: false)
        let healthyAgain = await Self.waitUntil { !state.pingFailed && state.quickLatencyMs == 18 }
        XCTAssertTrue(healthyAgain)
        XCTAssertNil(state.quickPublicStatus)
        try await Task.sleep(for: .milliseconds(40))
        let countDuringCooldown = await statusRecorder.count()
        XCTAssertEqual(countDuringCooldown, 1)

        // Advance to t=+5s -> next healthy tick triggers the deferred recovery and restores pill.
        clock.advance(by: .seconds(3))
        let recovered2 = await Self.waitUntil {
            state.quickPublicStatus?.formattedOnlineUsersBadge == "4/16"
        }
        XCTAssertTrue(recovered2)
        let count2 = await statusRecorder.count()
        XCTAssertEqual(count2, 2)

        state.surfaceDidDisappear("compact")
    }

    @MainActor
    func testOfflineToOnlineRecoveryCooldownAndDeferredRefresh() async throws {
        let clock = MutableClock()
        let bookmark = MumboServerBookmark(
            name: "Flaky",
            baseURLString: "https://flaky.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let healthRecorder = HealthConcurrencyRecorder()
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 15, shouldFail: true)
        let statusRecorder = ProbeCallRecorder()
        let model = FavouriteServerProbeViewModel(
            probeHandler: { url in
                await statusRecorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 5, maxUsers: 20), rttMs: 15)
            },
            healthProbeHandler: { url in
                try await healthRecorder.probe(url)
            },
            recoveryCooldown: .seconds(5),
            nowProvider: { clock.now() }
        )

        // First /healthz fails -> bookmark offline.
        _ = await model.probeHealthzAll(bookmarks: [bookmark])
        XCTAssertTrue(model.failedIDs.contains(bookmark.id))
        let statusAfterFail = await statusRecorder.count()
        XCTAssertEqual(statusAfterFail, 0)

        // Recover at t=0 -> fires 1 recovery /api/v1/status refresh and restores status.
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 18, shouldFail: false)
        _ = await model.probeHealthzAll(bookmarks: [bookmark])
        let recovered1 = await Self.waitUntil {
            model.resultsByID[bookmark.id]?.status.formattedOnlineUsersBadge == "5/20"
        }
        XCTAssertTrue(recovered1)
        let count1 = await statusRecorder.count()
        XCTAssertEqual(count1, 1)

        // Fail and recover again at t=+2s (< 5s cooldown) -> NO second /api/v1/status yet.
        clock.advance(by: .seconds(2))
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 18, shouldFail: true)
        _ = await model.probeHealthzAll(bookmarks: [bookmark])
        XCTAssertTrue(model.failedIDs.contains(bookmark.id))
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 19, shouldFail: false)
        _ = await model.probeHealthzAll(bookmarks: [bookmark])
        XCTAssertEqual(model.latencyMs(for: bookmark.id), 19)
        XCTAssertFalse(model.failedIDs.contains(bookmark.id))
        try await Task.sleep(for: .milliseconds(25))
        let countDuringCooldown = await statusRecorder.count()
        XCTAssertEqual(countDuringCooldown, 1, "Recovery within 5 s cooldown must suppress duplicate /api/v1/status")

        // Advance to t=+5s (>= 5s cooldown) -> deferred recovery fires cleanly.
        clock.advance(by: .seconds(3))
        _ = await model.probeHealthzAll(bookmarks: [bookmark])
        let recovered2 = await Self.waitUntil { await statusRecorder.count() == 2 }
        XCTAssertTrue(recovered2)
        XCTAssertEqual(model.resultsByID[bookmark.id]?.status.formattedOnlineUsersBadge, "5/20")
        let sawCancel = await healthRecorder.sawCancellation
        XCTAssertFalse(sawCancel)
    }

    @MainActor
    func testFavouriteServerPeriodicProbingLifecycle() async throws {
        let bookmark = MumboServerBookmark(
            name: "Sheet",
            baseURLString: "https://sheet.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        let healthRecorder = HealthConcurrencyRecorder()
        await healthRecorder.setBehavior(delay: .zero, nextRTT: 17, shouldFail: false)
        let statusRecorder = ProbeCallRecorder()
        let model = FavouriteServerProbeViewModel(
            probeHandler: { url in
                await statusRecorder.record(url)
                return MumboStatusProbeResult(status: Self.makeStatus(activeUsers: 3, maxUsers: 12), rttMs: 12)
            },
            healthProbeHandler: { url in
                try await healthRecorder.probe(url)
            }
        )

        model.probeAll(bookmarks: [bookmark])
        let loaded = await Self.waitUntil { model.resultsByID[bookmark.id] != nil }
        XCTAssertTrue(loaded)

        model.startPeriodicProbing(
            bookmarksProvider: { [bookmark] },
            healthInterval: .milliseconds(15),
            statusInterval: .seconds(3600)
        )
        XCTAssertTrue(model.isHealthPingActive)
        XCTAssertTrue(model.isStatusRefreshActive)

        let ticked = await Self.waitUntil { await healthRecorder.count() >= 2 }
        XCTAssertTrue(ticked)
        XCTAssertEqual(model.resultsByID[bookmark.id]?.rttMs, 17)
        XCTAssertEqual(model.resultsByID[bookmark.id]?.status.formattedOnlineUsersBadge, "3/12")
        let sawCancel = await healthRecorder.sawCancellation
        XCTAssertFalse(sawCancel)

        model.stopPeriodicProbing()
        XCTAssertFalse(model.isHealthPingActive)
        XCTAssertFalse(model.isStatusRefreshActive)
        let pausedCount = await healthRecorder.count()
        try await Task.sleep(for: .milliseconds(60))
        let countAfterPause = await healthRecorder.count()
        XCTAssertEqual(countAfterPause, pausedCount)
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
