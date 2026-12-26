import Foundation
import MumboCore
import MumboUI
import SwiftUI
import XCTest

final class TypingIndicatorUITests: XCTestCase {
    private func makeParticipant(
        id: String,
        name: String,
        offsetSeconds: TimeInterval = 0
    ) -> TypingParticipant {
        let now = Date(timeIntervalSince1970: 1_798_243_200) // 2026-12-26T00:00:00Z
        return TypingParticipant(
            identity: id,
            displayName: name,
            hasAvatar: true,
            avatarETag: "etag-\(id)",
            expiresAt: now.addingTimeInterval(6),
            updatedAt: now.addingTimeInterval(offsetSeconds)
        )
    }

    func testCanonicalDesignTokensAndAvatarStackCap() {
        XCTAssertEqual(MumboTypingIndicatorUIStyle.miniAvatarSize, 18)
        XCTAssertEqual(MumboTypingIndicatorUIStyle.miniAvatarOverlap, -4)
        XCTAssertEqual(MumboTypingIndicatorUIStyle.miniAvatarRingWidth, 1.5)
        XCTAssertEqual(MumboTypingIndicatorUIStyle.maxVisibleMiniAvatars, 3)

        let four = [
            makeParticipant(id: "a", name: "Alice"),
            makeParticipant(id: "b", name: "Bob"),
            makeParticipant(id: "c", name: "Carol"),
            makeParticipant(id: "d", name: "Dave"),
        ]
        let slice = IMessageTypingIndicatorBubble.sliceAvatars(for: four)
        XCTAssertEqual(slice.visible.map(\.identity), ["a", "b", "c"])
        XCTAssertEqual(slice.overflowCount, 1)

        let two = Array(four.prefix(2))
        let twoSlice = IMessageTypingIndicatorBubble.sliceAvatars(for: two)
        XCTAssertEqual(twoSlice.visible.map(\.identity), ["a", "b"])
        XCTAssertEqual(twoSlice.overflowCount, 0)
    }

    func testLocalizedCaptionsForEnglishAndSimplifiedChinese() {
        let en = Locale(identifier: "en")
        let zh = Locale(identifier: "zh-Hans")

        let alice = makeParticipant(id: "a", name: "Alice")
        let bob = makeParticipant(id: "b", name: "Bob")
        let carol = makeParticipant(id: "c", name: "Carol")
        let dave = makeParticipant(id: "d", name: "Dave")

        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [], locale: en), "")
        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [], locale: zh), "")

        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [alice], locale: en), "Alice is typing…")
        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [alice], locale: zh), "Alice 正在输入…")

        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [alice, bob], locale: en), "Alice and Bob are typing…")
        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [alice, bob], locale: zh), "Alice、Bob 正在输入…")

        XCTAssertEqual(
            IMessageTypingIndicatorBubble.localizedCaption(for: [alice, bob, carol, dave], locale: en),
            "Alice, Bob, and 2 more are typing…"
        )
        XCTAssertEqual(
            IMessageTypingIndicatorBubble.localizedCaption(for: [alice, bob, carol, dave], locale: zh),
            "Alice、Bob 等 4 人正在输入…"
        )

        // Blank display name falls back to identity.
        let blankName = makeParticipant(id: "user-42", name: "   ")
        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [blankName], locale: en), "user-42 is typing…")
        XCTAssertEqual(IMessageTypingIndicatorBubble.localizedCaption(for: [blankName], locale: zh), "user-42 正在输入…")
    }

    func testLegacyCompatibilityAndReduceMotionDegradation() {
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: []), "")
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Alice"]), "Alice typing")
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Alice", "Bob"]), "Alice and Bob typing")
        XCTAssertEqual(
            IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Alice", "Bob", "Carol"]),
            "Alice, Bob, and 1 more typing"
        )

        XCTAssertEqual(IMessageTypingIndicatorBubble.dotOffset(dotIndex: 0, timeSeconds: 0.24, reduceMotion: true), 0)
        XCTAssertEqual(IMessageTypingIndicatorBubble.dotOpacity(dotIndex: 0, timeSeconds: 0.24, reduceMotion: true), 0.45)
        XCTAssertLessThan(IMessageTypingIndicatorBubble.dotOffset(dotIndex: 0, timeSeconds: 0.24, reduceMotion: false), 0)

        let legacyBubble = IMessageTypingIndicatorBubble(participants: ["Alice"], staticPhaseSeconds: 0.24)
        XCTAssertEqual(legacyBubble.participants, ["Alice"])
        XCTAssertTrue(legacyBubble.typingParticipants.isEmpty)

        let richBubble = IMessageTypingIndicatorBubble(
            typingParticipants: [makeParticipant(id: "a", name: "Alice")],
            serverKey: "srv",
            localIdentity: "me",
            locale: Locale(identifier: "zh-Hans"),
            staticPhaseSeconds: 0.24
        )
        XCTAssertEqual(richBubble.typingParticipants.count, 1)
        XCTAssertEqual(richBubble.participants, ["Alice"])
    }

    func testMessagesViewAcceptsRichTypingParticipantsAndCallback() {
        let channel = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Lobby",
            description: "",
            position: 0,
            maxUsers: 0,
            roomName: "mumbo-root",
            createdAt: "2026-12-26T00:00:00Z"
        )
        let typingItems = [makeParticipant(id: "alice", name: "Alice")]
        let view = MessagesView(
            channel: channel,
            messages: [],
            isJoined: true,
            localIdentity: "me",
            typingParticipantItems: typingItems,
            onComposerTypingChanged: { _ in },
            onSendMessage: { _ in true }
        )
        XCTAssertEqual(view.typingParticipantItems, typingItems)
        XCTAssertNotNil(view.onComposerTypingChanged)
    }
}
