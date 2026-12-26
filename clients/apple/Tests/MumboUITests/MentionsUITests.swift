import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class MentionsUITests: XCTestCase {
    // MARK: - Keyboard Navigation Policy

    func testKeyboardPrecedenceWithMentionPopoverOpenVsClosed() {
        // Return key
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: false, optionPressed: false, isMentionPopoverOpen: true),
            .acceptCompletion
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: true, shiftPressed: false, optionPressed: false, isMentionPopoverOpen: true),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: true, optionPressed: false, isMentionPopoverOpen: true),
            .insertNewline
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: false, optionPressed: false, isMentionPopoverOpen: false),
            .submit
        )

        // Tab key
        XCTAssertEqual(MumboPasteInspector.actionForTabKey(hasMarkedText: false, isMentionPopoverOpen: true), .acceptCompletion)
        XCTAssertEqual(MumboPasteInspector.actionForTabKey(hasMarkedText: true, isMentionPopoverOpen: true), .passThrough)
        XCTAssertEqual(MumboPasteInspector.actionForTabKey(hasMarkedText: false, isMentionPopoverOpen: false), .passThrough)

        // Up / Down arrows
        XCTAssertEqual(MumboPasteInspector.actionForArrowKey(isUp: true, hasMarkedText: false, isMentionPopoverOpen: true), .moveSelectionUp)
        XCTAssertEqual(MumboPasteInspector.actionForArrowKey(isUp: false, hasMarkedText: false, isMentionPopoverOpen: true), .moveSelectionDown)
        XCTAssertEqual(MumboPasteInspector.actionForArrowKey(isUp: true, hasMarkedText: true, isMentionPopoverOpen: true), .passThrough)
        XCTAssertEqual(MumboPasteInspector.actionForArrowKey(isUp: false, hasMarkedText: false, isMentionPopoverOpen: false), .passThrough)

        // Escape precedence: IME > Quick Look > Mention Popover > Blur composer
        XCTAssertEqual(MumboPasteInspector.actionForEscapeKey(hasMarkedText: true, isQuickLookOpen: false, isMentionPopoverOpen: true), .passThrough)
        XCTAssertEqual(MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: true, isMentionPopoverOpen: true), .passThrough)
        XCTAssertEqual(MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: false, isMentionPopoverOpen: true), .dismissCompletion)
        XCTAssertEqual(MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: false, isMentionPopoverOpen: false), .dismissFocus)
    }

    func testSelectionWrapNavigation() {
        XCTAssertEqual(MumboMentionNavigation.moveIndex(current: 0, delta: -1, count: 4), 3)
        XCTAssertEqual(MumboMentionNavigation.moveIndex(current: 3, delta: 1, count: 4), 0)
        XCTAssertEqual(MumboMentionNavigation.moveIndex(current: 1, delta: 1, count: 4), 2)
        XCTAssertEqual(MumboMentionNavigation.clampedIndex(9, count: 3), 2)
        XCTAssertEqual(MumboMentionNavigation.clampedIndex(-2, count: 3), 0)
        XCTAssertEqual(MumboMentionNavigation.clampedIndex(5, count: 0), 0)
    }

    // MARK: - Bubble Highlight & Inline Mention Link Resolution

    func testMentionBubbleHighlightResolution() {
        let selfMsg = MumboChatMessage(
            senderID: "alex",
            senderName: "Alex",
            channelID: "lobby",
            body: "@maya hi",
            mentionIdentities: ["maya"],
            mentionAll: false
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: selfMsg, localIdentity: "maya", isMine: false, isDirectMessage: false, isFailed: false),
            .selfMention
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: selfMsg, localIdentity: "maya", isMine: true, isDirectMessage: false, isFailed: false),
            .none
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: selfMsg, localIdentity: "maya", isMine: false, isDirectMessage: true, isFailed: false),
            .none
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: selfMsg, localIdentity: "maya", isMine: false, isDirectMessage: false, isFailed: true),
            .none
        )

        let allMsg = MumboChatMessage(
            senderID: "alex",
            senderName: "Alex",
            channelID: "lobby",
            body: "@all standup in 5m",
            mentionIdentities: [],
            mentionAll: true
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: allMsg, localIdentity: "maya", isMine: false, isDirectMessage: false, isFailed: false),
            .mentionAll
        )
        XCTAssertEqual(
            MumboMentionBubbleHighlight.resolve(for: allMsg, localIdentity: "maya", isMine: false, isDirectMessage: true, isFailed: false),
            .none
        )
    }

    func testRestrictedMessageBodyMentionLinksAndOutgoingContrast() {
        let attr = RestrictedMessageBodyView.attributedStringWithMentions(
            from: [.text("Ping @maya and @all")],
            isOutgoing: false,
            colorScheme: .light,
            mentionIdentities: ["maya"],
            mentionAll: true,
            localIdentity: "maya",
            mentionDisplayNames: ["maya": "Maya Lin"],
            isDirectMessage: false,
            allDisplayLabel: "all"
        )
        let links = attr.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(RestrictedMessageBodyView.mentionIdentity(from: links[0]), "maya")
        XCTAssertNil(RestrictedMessageBodyView.mentionIdentity(from: URL(string: "https://example.com")!))
        XCTAssertTrue(String(attr.characters).contains("@Maya Lin"))
        XCTAssertTrue(String(attr.characters).contains("@all"))

        // #525 composer invariants stay untouched
        XCTAssertEqual(MumboComposerLayout.plusMenuItems.count, 7)
        XCTAssertFalse(MumboComposerLayout.showsEmbeddedSendButton(canSubmit: false))
        XCTAssertTrue(MumboComposerLayout.showsEmbeddedSendButton(canSubmit: true))
    }
}
