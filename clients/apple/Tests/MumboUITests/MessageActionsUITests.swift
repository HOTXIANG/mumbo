import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

#if canImport(AppKit)
import AppKit
#endif

@MainActor
final class MessageActionsUITests: XCTestCase {
    func testQuoteResolutionFindsDeletedAndMissingOriginals() {
        let original = MumboChatMessage(
            serverMessageID: "m-orig",
            senderID: "maya",
            senderName: "Maya",
            channelID: "studio",
            body: "Sound check at 3pm?"
        )
        let deleted = MumboChatMessage(
            serverMessageID: "m-del",
            senderID: "sam",
            senderName: "Sam",
            channelID: "studio",
            body: "",
            deletedAt: Date()
        )
        let list = [original, deleted]

        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-orig", in: list), .found(original))
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-del", in: list), .deleted(deleted))
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-expired", in: list), .unavailable)
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: nil, in: list), .unavailable)
    }

    func testStyleTokensAndQuickEmojis() {
        XCTAssertEqual(MumboReactionPolicy.quickEmojis.count, 6)
        XCTAssertEqual(MumboMessageActionsStyle.replyBarWidth, 2.5)
        XCTAssertEqual(MumboMessageActionsStyle.reactionPillMinHeight, 24)
        XCTAssertEqual(MumboMessageActionsStyle.composerBannerCornerRadius, 12)
    }

    func testPreviewTextHandlesBodyPhotosAndTombstone() {
        let textMsg = MumboChatMessage(
            serverMessageID: "m1", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "Line 1\nLine 2"
        )
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: textMsg), "Line 1 Line 2")

        let deletedMsg = textMsg.applyingDeletion()
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: deletedMsg), "Original message was deleted")

        let singlePhoto = MumboChatMessage(
            serverMessageID: "m2", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "", attachmentIDs: ["a1"]
        )
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: singlePhoto), "Photo")

        let multiPhoto = MumboChatMessage(
            serverMessageID: "m3", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "", attachmentIDs: ["a1", "a2", "a3"]
        )
        XCTAssertFalse(MumboMessageActionsStyle.previewText(for: multiPhoto).isEmpty)
    }
}
