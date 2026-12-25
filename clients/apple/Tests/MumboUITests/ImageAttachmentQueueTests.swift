import Foundation
import MumboCore
import XCTest
@testable import MumboUI

final class ImageAttachmentQueueTests: XCTestCase {
    private func makeAttachment(id: String, mimeType: String = "image/jpeg") -> MumboAttachment {
        MumboAttachment(
            id: id,
            mimeType: mimeType,
            width: 800,
            height: 600,
            sizeBytes: 12_345,
            url: "/api/v1/attachments/\(id)",
            thumbURL: "/api/v1/attachments/\(id)?variant=thumb",
            createdAt: "2026-12-25T00:00:00Z"
        )
    }

    func testEnforcesMaxTenAttachmentsPerMessage() {
        var queue = MumboPendingAttachmentQueue()
        XCTAssertEqual(queue.maxItems, MumboAttachmentUploadLimits.maxAttachmentsPerMessage)
        XCTAssertEqual(queue.maxItems, 10)
        XCTAssertEqual(queue.remainingCapacity, 10)
        XCTAssertFalse(queue.isFull)

        for index in 0..<10 {
            let item = queue.enqueue(
                channelID: "ch-general",
                filename: "img-\(index).jpg",
                sourceData: Data([UInt8(index)])
            )
            XCTAssertNotNil(item)
        }

        XCTAssertEqual(queue.items.count, 10)
        XCTAssertEqual(queue.remainingCapacity, 0)
        XCTAssertTrue(queue.isFull)

        let overflow = queue.enqueue(
            channelID: "ch-general",
            filename: "img-10.jpg",
            sourceData: Data([99])
        )
        XCTAssertNil(overflow)
        XCTAssertEqual(queue.items.count, 10)
    }

    func testConcurrentTransitionsRetryAndSourceDataRelease() {
        var queue = MumboPendingAttachmentQueue()
        let first = queue.enqueue(
            channelID: "ch-1",
            filename: "first.png",
            sourceData: Data("raw-first".utf8)
        )!
        let second = queue.enqueue(
            channelID: "ch-1",
            filename: "second.png",
            sourceData: Data("raw-second".utf8)
        )!

        // Both start compressing concurrently.
        XCTAssertTrue(queue.hasInFlightUploads)
        XCTAssertFalse(queue.canSubmit(trimmedDraft: "hello", isJoined: true, isSending: false))

        // First advances to uploading -> uploaded; sourceData is released.
        XCTAssertTrue(queue.markUploading(localID: first.localID, channelID: "ch-1", filename: "first.jpg"))
        XCTAssertEqual(queue.item(for: first.localID)?.filename, "first.jpg")
        XCTAssertEqual(queue.item(for: first.localID)?.status, .uploading)
        XCTAssertTrue(queue.hasInFlightUploads)

        let att1 = makeAttachment(id: "att-1")
        XCTAssertTrue(queue.markUploaded(localID: first.localID, channelID: "ch-1", attachment: att1))
        XCTAssertNil(queue.item(for: first.localID)?.sourceData)
        XCTAssertEqual(queue.readyAttachmentIDs, ["att-1"])

        // Second fails while retaining sourceData for retry; submit is no longer blocked.
        XCTAssertTrue(queue.markFailed(localID: second.localID, channelID: "ch-1", errorMessage: "Network offline"))
        XCTAssertNotNil(queue.item(for: second.localID)?.sourceData)
        XCTAssertFalse(queue.hasInFlightUploads)
        XCTAssertEqual(queue.failedItems.count, 1)
        XCTAssertEqual(queue.readyAttachmentIDs, ["att-1"])
        XCTAssertTrue(queue.canSubmit(trimmedDraft: "", isJoined: true, isSending: false))

        // Cannot retry an already-uploaded item.
        XCTAssertNil(queue.beginRetry(localID: first.localID, channelID: "ch-1"))

        // Retry transitions failed item back to compressing and blocks submit again.
        let retried = queue.beginRetry(localID: second.localID, channelID: "ch-1")
        XCTAssertEqual(retried?.localID, second.localID)
        XCTAssertEqual(queue.item(for: second.localID)?.status, .compressing)
        XCTAssertTrue(queue.hasInFlightUploads)
        XCTAssertFalse(queue.canSubmit(trimmedDraft: "hello", isJoined: true, isSending: false))

        // Completing retry releases sourceData and exposes both ready IDs in order.
        let att2 = makeAttachment(id: "att-2")
        XCTAssertTrue(queue.markUploading(localID: second.localID, channelID: "ch-1"))
        XCTAssertTrue(queue.markUploaded(localID: second.localID, channelID: "ch-1", attachment: att2))
        XCTAssertNil(queue.item(for: second.localID)?.sourceData)
        XCTAssertEqual(queue.readyAttachmentIDs, ["att-1", "att-2"])
        XCTAssertTrue(queue.canSubmit(trimmedDraft: "", isJoined: true, isSending: false))
    }

    func testCancelRemoveAndSubmitGating() {
        var queue = MumboPendingAttachmentQueue()
        let a = queue.enqueue(channelID: "ch-1", filename: "a.jpg", sourceData: Data("a".utf8))!
        let b = queue.enqueue(channelID: "ch-1", filename: "b.jpg", sourceData: Data("b".utf8))!

        XCTAssertFalse(queue.canSubmit(trimmedDraft: "", isJoined: false, isSending: false))
        XCTAssertFalse(queue.canSubmit(trimmedDraft: "hi", isJoined: false, isSending: false))
        XCTAssertFalse(queue.canSubmit(trimmedDraft: "hi", isJoined: true, isSending: true))

        // Removing in-flight item drops its sourceData and unblocks remaining ready item.
        XCTAssertTrue(queue.markUploaded(localID: b.localID, channelID: "ch-1", attachment: makeAttachment(id: "att-b")))
        XCTAssertFalse(queue.canSubmit(trimmedDraft: "", isJoined: true, isSending: false))

        let removed = queue.remove(localID: a.localID)
        XCTAssertEqual(removed?.localID, a.localID)
        XCTAssertNil(removed?.sourceData)
        XCTAssertEqual(queue.remainingCapacity, 9)
        XCTAssertTrue(queue.canSubmit(trimmedDraft: "", isJoined: true, isSending: false))
    }

    func testTakeReadyItemsAndRestorePreservesFailedItems() {
        var queue = MumboPendingAttachmentQueue()
        let ok = queue.enqueue(channelID: "ch-1", filename: "ok.jpg", sourceData: Data("ok".utf8))!
        let bad = queue.enqueue(channelID: "ch-1", filename: "bad.jpg", sourceData: Data("bad".utf8))!

        XCTAssertTrue(queue.markUploaded(localID: ok.localID, channelID: "ch-1", attachment: makeAttachment(id: "att-ok")))
        XCTAssertTrue(queue.markFailed(localID: bad.localID, channelID: "ch-1", errorMessage: "Timeout"))

        let taken = queue.takeReadyItems()
        XCTAssertEqual(taken.map(\.localID), [ok.localID])
        XCTAssertEqual(queue.items.map(\.localID), [bad.localID])

        queue.restoreItems(taken)
        XCTAssertEqual(queue.items.count, 2)
        XCTAssertEqual(queue.readyAttachmentIDs, ["att-ok"])
        XCTAssertEqual(queue.failedItems.map(\.localID), [bad.localID])
        XCTAssertNil(queue.item(for: ok.localID)?.sourceData)
    }

    func testChannelSwitchScopingAndStaleMutationRejection() {
        var queue = MumboPendingAttachmentQueue()
        let ch1Item = queue.enqueue(channelID: "ch-1", filename: "old.jpg", sourceData: Data("1".utf8))!
        let ch2Item = queue.enqueue(channelID: "ch-2", filename: "new.jpg", sourceData: Data("2".utf8))!

        // Reject mutations using mismatched channelID.
        XCTAssertFalse(queue.markUploading(localID: ch1Item.localID, channelID: "ch-2"))
        XCTAssertFalse(queue.markUploaded(localID: ch1Item.localID, channelID: "ch-2", attachment: makeAttachment(id: "stale")))
        XCTAssertFalse(queue.markFailed(localID: ch1Item.localID, channelID: "ch-2", errorMessage: "stale"))

        // Switching to ch-2 drops ch-1 items and reports their localIDs for task cancellation.
        let cancelledIDs = queue.scopeToChannel("ch-2")
        XCTAssertEqual(cancelledIDs, [ch1Item.localID])
        XCTAssertEqual(queue.items.map(\.localID), [ch2Item.localID])
        XCTAssertEqual(queue.items(for: "ch-1").count, 0)
        XCTAssertEqual(queue.items(for: "ch-2").count, 1)

        // Switching to ch-3 clears ch-2 items cleanly.
        let cleared = queue.scopeToChannel("ch-3")
        XCTAssertEqual(cleared, [ch2Item.localID])
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertEqual(queue.remainingCapacity, 10)
    }
}
