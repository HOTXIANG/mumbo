import CoreGraphics
import Foundation
import ImageIO
import MumboCore
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import MumboUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

final class ScrollPerformanceAndCacheTests: XCTestCase {
    private static let baseTimestamp: TimeInterval = 1_798_243_200 // 2026-12-26T00:00:00Z

    private func makeSyntheticPNG(width: Int = 16, height: Int = 16) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ScrollPerformanceAndCacheTests", code: 1)
        }
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = context.makeImage() else {
            throw NSError(domain: "ScrollPerformanceAndCacheTests", code: 2)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "ScrollPerformanceAndCacheTests", code: 3)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func makePlatformTestImage() -> PlatformImage {
        #if canImport(UIKit)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        return renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        #elseif canImport(AppKit)
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        return image
        #endif
    }

    @MainActor
    func testMessageTimelineMemoizerHitsEvictsAndInvalidatesCorrectly() {
        let memoizer = MumboMessageTimelineMemoizer(capacity: 2)
        let baseDate = Date(timeIntervalSince1970: Self.baseTimestamp)

        let msg1 = MumboChatMessage(
            serverMessageID: "m-1",
            seq: 1,
            senderID: "alice",
            senderName: "Alice",
            channelID: "root",
            body: "Hello",
            sentAt: baseDate
        )
        let msg2 = MumboChatMessage(
            serverMessageID: "m-2",
            seq: 2,
            senderID: "alice",
            senderName: "Alice",
            channelID: "root",
            body: "World",
            sentAt: baseDate.addingTimeInterval(30)
        )
        let cursor = MumboReadCursor(
            identity: "bob",
            channelID: "root",
            lastReadMessageID: "m-2",
            lastReadSeq: 2,
            unreadCount: 0,
            updatedAt: "2026-12-26T00:01:00Z",
            displayName: "Bob"
        )

        let first = memoizer.resolve(
            messages: [msg1, msg2],
            cursors: [cursor],
            excludingIdentity: "alice",
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: []
        )
        XCTAssertEqual(memoizer.misses, 1)
        XCTAssertEqual(memoizer.hits, 0)
        XCTAssertEqual(first.timeline.count, 1)
        XCTAssertEqual(first.watermarksByMessageID["m-2"]?.map(\.id), ["bob"])

        // Identical inputs hit cache without recomputation.
        let second = memoizer.resolve(
            messages: [msg1, msg2],
            cursors: [cursor],
            excludingIdentity: "alice",
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: []
        )
        XCTAssertEqual(memoizer.hits, 1)
        XCTAssertEqual(memoizer.misses, 1)
        XCTAssertEqual(second.timeline.count, 1)

        // Two distinct inputs force bounded LRU eviction (capacity = 2).
        let msg3 = MumboChatMessage(
            serverMessageID: "m-3",
            seq: 3,
            senderID: "bob",
            senderName: "Bob",
            channelID: "root",
            body: "Hey!",
            sentAt: baseDate.addingTimeInterval(90)
        )
        _ = memoizer.resolve(
            messages: [msg1],
            cursors: [],
            excludingIdentity: "alice",
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: []
        )
        _ = memoizer.resolve(
            messages: [msg1, msg2, msg3],
            cursors: [cursor],
            excludingIdentity: "alice",
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: []
        )
        XCTAssertEqual(memoizer.count, 2)
        XCTAssertEqual(memoizer.evictions, 1)
    }

    @MainActor
    func testMessageTimelineMemoizerInvalidatesOnCalendarChangeAndSyncsSeparators() {
        let memoizer = MumboMessageTimelineMemoizer(capacity: 4)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var est = Calendar(identifier: .gregorian)
        est.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!

        // 899 s merges with 1 separator; 900 s splits with 2 separators.
        let base = utc.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 0))!
        let m1 = MumboChatMessage(serverMessageID: "s-1", seq: 1, senderID: "alice", senderName: "Alice", channelID: "root", body: "a", sentAt: base)
        let m899 = MumboChatMessage(serverMessageID: "s-2", seq: 2, senderID: "alice", senderName: "Alice", channelID: "root", body: "b", sentAt: base.addingTimeInterval(899))
        let m900 = MumboChatMessage(serverMessageID: "s-3", seq: 3, senderID: "alice", senderName: "Alice", channelID: "root", body: "c", sentAt: base.addingTimeInterval(900))

        let merged = memoizer.resolve(
            messages: [m1, m899],
            cursors: [],
            excludingIdentity: nil,
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: [],
            calendar: utc
        )
        XCTAssertEqual(merged.timeline.count, 1)
        XCTAssertEqual(merged.separatorIDs.count, 1)

        let split = memoizer.resolve(
            messages: [m1, m900],
            cursors: [],
            excludingIdentity: nil,
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: [],
            calendar: utc
        )
        XCTAssertEqual(split.timeline.count, 2)
        XCTAssertEqual(split.separatorIDs, Set(split.timeline.map(\.id)))

        // Changing calendar invalidates cache: 23:59 -> 00:01 UTC splits in UTC, merges in EST (18:59 -> 19:01).
        let lateNight = utc.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 23, minute: 59))!
        let nextDay = utc.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 0, minute: 1))!
        let nightMsg = MumboChatMessage(serverMessageID: "n-1", seq: 4, senderID: "alice", senderName: "Alice", channelID: "root", body: "night", sentAt: lateNight)
        let morningMsg = MumboChatMessage(serverMessageID: "n-2", seq: 5, senderID: "alice", senderName: "Alice", channelID: "root", body: "morning", sentAt: nextDay)

        let utcSnap = memoizer.resolve(
            messages: [nightMsg, morningMsg],
            cursors: [],
            excludingIdentity: nil,
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: [],
            calendar: utc
        )
        let missesAfterUTC = memoizer.misses
        XCTAssertEqual(utcSnap.timeline.count, 2)
        XCTAssertEqual(utcSnap.separatorIDs.count, 2)

        let estSnap = memoizer.resolve(
            messages: [nightMsg, morningMsg],
            cursors: [],
            excludingIdentity: nil,
            socialPreferences: [:],
            presenceParticipants: [],
            channelParticipants: [],
            calendar: est
        )
        XCTAssertEqual(memoizer.misses, missesAfterUTC + 1)
        XCTAssertEqual(estSnap.timeline.count, 1)
        XCTAssertEqual(estSnap.separatorIDs.count, 1)
    }

    @MainActor
    func testRestrictedMessageBodyCacheBoundsAndMemoryWarningEviction() {
        let cache = MumboRestrictedMessageBodyCache(maxEntries: 2)
        let keyA = MumboRestrictedMessageBodyCache.CacheKey(
            text: "Hello @alice",
            isMarkdown: true,
            isOutgoing: false,
            isDarkScheme: true,
            mentionIdentities: ["alice"],
            mentionAll: false,
            localIdentity: "bob",
            mentionDisplayNames: ["alice": "Alice"],
            isDirectMessage: false,
            allDisplayLabel: "all"
        )
        let keyB = MumboRestrictedMessageBodyCache.CacheKey(
            text: "Second message",
            isMarkdown: false,
            isOutgoing: true,
            isDarkScheme: true,
            mentionIdentities: [],
            mentionAll: false,
            localIdentity: "bob",
            mentionDisplayNames: [:],
            isDirectMessage: false,
            allDisplayLabel: "all"
        )
        let keyC = MumboRestrictedMessageBodyCache.CacheKey(
            text: "Third message",
            isMarkdown: false,
            isOutgoing: false,
            isDarkScheme: false,
            mentionIdentities: [],
            mentionAll: false,
            localIdentity: "bob",
            mentionDisplayNames: [:],
            isDirectMessage: true,
            allDisplayLabel: "all"
        )

        var buildCount = 0
        _ = cache.blocks(for: keyA, colorScheme: .dark) {
            buildCount += 1
            return [.paragraph(attributed: AttributedString("Hello"))]
        }
        _ = cache.blocks(for: keyA, colorScheme: .dark) {
            buildCount += 1
            return [.paragraph(attributed: AttributedString("Should not rebuild"))]
        }
        XCTAssertEqual(buildCount, 1)
        XCTAssertEqual(cache.hits, 1)
        XCTAssertEqual(cache.misses, 1)

        _ = cache.blocks(for: keyB, colorScheme: .dark) { [.paragraph(attributed: AttributedString("B"))] }
        _ = cache.blocks(for: keyC, colorScheme: .light) { [.paragraph(attributed: AttributedString("C"))] }
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.evictions, 1)

        cache.handleMemoryWarning()
        XCTAssertEqual(cache.count, 0)
    }

    @MainActor
    func testAttachmentDimensionCacheEnforcesLRUAndCornerColorsClearOnMemoryWarning() {
        let dimCache = MumboAttachmentDimensionCache(maxEntries: 2)
        dimCache.record(CGSize(width: 100, height: 80), for: "a")
        dimCache.record(CGSize(width: 200, height: 160), for: "b")
        XCTAssertEqual(dimCache.size(for: "a"), CGSize(width: 100, height: 80))
        dimCache.record(CGSize(width: 300, height: 240), for: "c")
        XCTAssertEqual(dimCache.count, 2)
        XCTAssertEqual(dimCache.evictions, 1)
        XCTAssertNil(dimCache.size(for: "b"))
        dimCache.clearAll()
        XCTAssertEqual(dimCache.count, 0)

        let cornerCache = MumboImageCornerColorSampler(maxEntries: 2)
        cornerCache.recordForTesting([.red, .blue], key: "img-1-R")
        cornerCache.recordForTesting([.green, .yellow], key: "img-2-R")
        XCTAssertNotNil(cornerCache.cachedColors(for: "img-1-R"))
        cornerCache.recordForTesting([.orange, .purple], key: "img-3-R")
        XCTAssertEqual(cornerCache.count, 2)
        XCTAssertEqual(cornerCache.evictions, 1)
        XCTAssertNil(cornerCache.cachedColors(for: "img-2-R"))
        cornerCache.handleMemoryWarning()
        XCTAssertEqual(cornerCache.count, 0)
    }

    func testAttachmentPrefetchCacheMemoryWarningTrimsMemoryAndPreservesDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-memwarn-test-\(UUID().uuidString)", isDirectory: true)
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempDir,
            maxMemoryBytes: 1_048_576,
            maxDiskBytes: 2_097_152,
            registerTerminationObserver: false
        )
        defer {
            cache.clearAll()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let pngData = try makeSyntheticPNG()
        let storedURL = try cache.storeOriginalData(
            pngData,
            attachmentID: "att-memwarn-1",
            mimeType: "image/png",
            pixelSize: CGSize(width: 16, height: 16)
        )
        XCTAssertNotNil(storedURL)

        let img = makePlatformTestImage()
        cache.storeImage(
            img,
            attachmentID: "att-memwarn-1",
            variant: .thumb,
            maxPixelSize: 128
        )
        XCTAssertEqual(cache.memoryItemCount, 1)
        XCTAssertEqual(cache.diskItemCount, 1)

        cache.handleMemoryWarning()
        XCTAssertEqual(cache.memoryItemCount, 0)
        XCTAssertEqual(cache.memoryByteCount, 0)
        XCTAssertEqual(cache.diskItemCount, 1)
        XCTAssertNil(
            cache.cachedImage(attachmentID: "att-memwarn-1", variant: .thumb, maxPixelSize: 128)
        )
    }

    func testInlineLiveVideoLifecyclePausesOffscreenBackgroundAndTearsDown() {
        var tracker = MumboInlineLiveVideoLifecycleTracker()
        let sampleURL = URL(fileURLWithPath: "/tmp/mumbo-live-sample.mov")

        tracker.markConfigured(url: sampleURL, isActive: true)
        XCTAssertEqual(tracker.phase, .playing)
        XCTAssertTrue(tracker.hasPlayer)
        XCTAssertTrue(tracker.hasLoopObserver)
        XCTAssertTrue(tracker.shouldPlay)

        // Scrolling offscreen detaches player from active visibility and removes loop observer.
        tracker.setActive(false)
        XCTAssertEqual(tracker.phase, .pausedOffscreen)
        XCTAssertFalse(tracker.hasLoopObserver)
        XCTAssertFalse(tracker.shouldPlay)

        // Restoring active state resumes playback.
        tracker.setActive(true)
        XCTAssertEqual(tracker.phase, .playing)
        XCTAssertTrue(tracker.hasLoopObserver)

        // Removing from window pauses immediately.
        tracker.setWindowAttached(false)
        XCTAssertEqual(tracker.phase, .pausedOffscreen)
        XCTAssertFalse(tracker.hasLoopObserver)
        tracker.setWindowAttached(true)
        XCTAssertEqual(tracker.phase, .playing)

        // Backgrounding pauses immediately.
        tracker.setAppInBackground(true)
        XCTAssertEqual(tracker.phase, .pausedOffscreen)
        XCTAssertFalse(tracker.hasLoopObserver)
        tracker.setAppInBackground(false)
        XCTAssertEqual(tracker.phase, .playing)

        // Dismantle releases player and observer cleanly.
        tracker.markTornDown()
        XCTAssertEqual(tracker.phase, .tornDown)
        XCTAssertFalse(tracker.hasPlayer)
        XCTAssertFalse(tracker.hasLoopObserver)
        XCTAssertNil(tracker.activeURL)
    }
}
