import Foundation
import MumboCore
import XCTest
@testable import MumboUI

private actor ProbeGate {
    private var continuations: [URL: CheckedContinuation<MumboStatusProbeResult, Error>] = [:]
    private var cancelledURLs: [URL] = []

    func wait(for url: URL) async throws -> MumboStatusProbeResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                continuations[url] = cont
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

final class FavouriteServerProbeTests: XCTestCase {
    @MainActor
    func testCancelAllCancelsInFlightAndDiscardsLateResults() async throws {
        let gate = ProbeGate()
        let url = URL(string: "https://one.example.com")!
        let bookmark = MumboServerBookmark(
            name: "One",
            baseURLString: url.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        let model = FavouriteServerProbeViewModel { target in
            try await gate.wait(for: target)
        }

        model.probeBookmark(bookmark)
        let genBefore = model.currentGeneration(for: bookmark.id)
        try await Task.sleep(for: .milliseconds(25))
        let pending = await gate.hasContinuation(for: url)
        XCTAssertTrue(pending)

        model.cancelAll()
        XCTAssertGreaterThan(model.currentGeneration(for: bookmark.id), genBefore)
        XCTAssertEqual(model.activeTaskCount(), 0)

        let late = MumboStatusProbeResult(
            status: MumboPublicStatus(status: "ok", version: "0.1.0", channelCount: 1, serverTime: "2026-12-24T19:30:00Z"),
            rttMs: 42,
            isReusedConnection: true
        )
        await gate.resolve(url: url, with: late)
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertNil(model.resultsByID[bookmark.id])
        XCTAssertFalse(model.failedIDs.contains(bookmark.id))
        let wasCancelled = await gate.didCancel(url)
        XCTAssertTrue(wasCancelled)
    }

    @MainActor
    func testEndpointChangeCancelsOldTaskAndDropsStaleGeneration() async throws {
        let gate = ProbeGate()
        let oldURL = URL(string: "https://old.example.com")!
        let newURL = URL(string: "https://new.example.com")!
        let id = UUID()
        let oldBookmark = MumboServerBookmark(
            id: id,
            name: "Server",
            baseURLString: oldURL.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        let newBookmark = MumboServerBookmark(
            id: id,
            name: "Server",
            baseURLString: newURL.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )

        let model = FavouriteServerProbeViewModel { target in
            try await gate.wait(for: target)
        }

        model.probeBookmark(oldBookmark)
        try await Task.sleep(for: .milliseconds(20))

        model.syncBookmarks([newBookmark])
        try await Task.sleep(for: .milliseconds(20))

        let oldCancelled = await gate.didCancel(oldURL)
        XCTAssertTrue(oldCancelled)

        let freshResult = MumboStatusProbeResult(
            status: MumboPublicStatus(status: "ok", version: "0.2.0", channelCount: 5, activeUsers: 3, maxUsers: 10, serverTime: "2026-12-24T19:31:00Z"),
            rttMs: 35,
            isReusedConnection: true
        )
        await gate.resolve(url: newURL, with: freshResult)
        try await Task.sleep(for: .milliseconds(25))

        let staleResult = MumboStatusProbeResult(
            status: MumboPublicStatus(status: "ok", version: "0.1.0", channelCount: 1, serverTime: "2026-12-24T19:30:00Z"),
            rttMs: 999,
            isReusedConnection: false
        )
        await gate.resolve(url: oldURL, with: staleResult)
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertEqual(model.resultsByID[id], freshResult)
    }

    @MainActor
    func testInvalidURLMarksFailedWithoutLeavingTask() {
        let bookmark = MumboServerBookmark(
            name: "Bad",
            baseURLString: "not a url",
            identity: "alice",
            displayName: "Alice"
        )
        let model = FavouriteServerProbeViewModel()
        model.probeBookmark(bookmark)
        XCTAssertTrue(model.failedIDs.contains(bookmark.id))
        XCTAssertNil(model.resultsByID[bookmark.id])
        XCTAssertEqual(model.activeTaskCount(), 0)
    }
}
