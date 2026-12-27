import Foundation
import XCTest
@testable import MumboCore

final class EmojiOnlyMessageClassifierTests: XCTestCase {
    private func makeMessage(
        body: String,
        kind: MumboChatMessage.Kind = .channel,
        deliveryState: MumboChatMessage.DeliveryState = .sent,
        attachmentIDs: [String] = [],
        deletedAt: Date? = nil,
        editedAt: Date? = nil
    ) -> MumboChatMessage {
        MumboChatMessage(
            serverMessageID: "srv-msg-1",
            senderID: "maya",
            senderName: "Maya",
            recipientID: kind == .directMessage ? "alex" : nil,
            channelID: kind == .directMessage ? "dm:alex" : "studio-lobby",
            body: body,
            deliveryState: deliveryState,
            kind: kind,
            attachmentIDs: attachmentIDs,
            editedAt: editedAt,
            deletedAt: deletedAt
        )
    }

    // MARK: - Canonical 32-Case Unicode Test Vector Matrix

    func testCanonical32UnicodeVectors() {
        let vectors: [(input: String, expected: EmojiOnlyDisplayMode, rationale: String)] = [
            ("😀", .singleLarge, "Single basic emoji (isEmojiPresentation)"),
            ("🔥", .singleLarge, "Single basic emoji (isEmojiPresentation)"),
            ("❤️", .singleLarge, "Text-default U+2764 + VS16 (U+FE0F)"),
            ("☀️", .singleLarge, "Text-default U+2600 + VS16 (U+FE0F)"),
            ("✈️", .singleLarge, "Text-default U+2708 + VS16 (U+FE0F)"),
            ("👍🏽", .singleLarge, "Base emoji + skin tone modifier"),
            ("👋🏻", .singleLarge, "Base emoji + light skin tone modifier"),
            ("👨‍👩‍👧‍👦", .singleLarge, "Family ZWJ sequence (1 grapheme)"),
            ("👩‍💻", .singleLarge, "Profession ZWJ sequence (1 grapheme)"),
            ("🏳️‍🌈", .singleLarge, "Rainbow flag ZWJ + VS16 sequence"),
            ("🐻‍❄️", .singleLarge, "Polar bear ZWJ + VS16 sequence"),
            ("🇺🇸", .singleLarge, "Regional indicator pair (US flag)"),
            ("🇨🇳", .singleLarge, "Regional indicator pair (CN flag)"),
            ("🇯🇵", .singleLarge, "Regional indicator pair (JP flag)"),
            ("1️⃣", .singleLarge, "Keycap sequence (1 + U+FE0F + U+20E3)"),
            ("#️⃣", .singleLarge, "Keycap sequence (# + U+FE0F + U+20E3)"),
            ("🏴󠁧󠁢󠁥󠁮󠁧󠁿", .singleLarge, "Tag sequence flag (England)"),
            (" 😀  🔥 ", .multiMedium, "2 emoji ignoring outer/inter-emoji whitespace"),
            ("😀🔥🎉", .multiMedium, "3 emoji"),
            ("😀🔥🎉🚀", .standard, "4 emoji (>= 4 falls back to bubble)"),
            ("1", .standard, "Plain ASCII digit (isEmoji == true, not emoji presentation)"),
            ("42", .standard, "Plain ASCII digits"),
            ("123", .standard, "Plain ASCII digits"),
            ("#", .standard, "Plain ASCII hash"),
            ("*", .standard, "Plain ASCII asterisk"),
            ("❤︎", .standard, "VS15 (U+FE0E) forces text presentation"),
            ("🇺", .standard, "Lone regional indicator"),
            ("😀!", .standard, "Emoji mixed with punctuation"),
            ("@maya 😀", .standard, "Emoji mixed with mention text"),
            (":smile:", .standard, "Unconverted ASCII shortcode"),
            ("   ", .standard, "Whitespace only"),
            ("https://example.com", .standard, "URL text"),
        ]

        XCTAssertEqual(vectors.count, 32, "Canonical matrix must contain exactly 32 vectors")

        for vector in vectors {
            let actual = EmojiOnlyMessageClassifier.classify(text: vector.input)
            XCTAssertEqual(
                actual,
                vector.expected,
                "Failed for vector \(String(reflecting: vector.input)) (\(vector.rationale))"
            )
        }
    }

    // MARK: - Additional Edge Cases

    func testAdditionalUnicodeEdgeCases() {
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: ""), .standard)
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: "1\u{20E3}"), .singleLarge)
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: "🇺🇸🇨🇳"), .multiMedium)
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: "🇺🇸🇺"), .standard)
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: "\u{FE0F}"), .standard)
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: "\u{200D}"), .standard)
    }

    // MARK: - Eligibility Gates (Channel Chat & 1:1 DM Parity)

    func testMessageEligibilityGates() {
        // Channel and DM both eligible.
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", kind: .channel)),
            .singleLarge
        )
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", kind: .directMessage)),
            .singleLarge
        )
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "😀🔥", kind: .directMessage)),
            .multiMedium
        )

        // In-flight sending state remains eligible.
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(
                message: makeMessage(body: "🔥", deliveryState: .sending)
            ),
            .singleLarge
        )

        // System events, deleted messages, attachments, and failed messages stay standard.
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", kind: .systemEvent)),
            .standard
        )
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", deletedAt: Date())),
            .standard
        )
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", attachmentIDs: ["att-1"])),
            .standard
        )
        XCTAssertEqual(
            EmojiOnlyMessageClassifier.classify(message: makeMessage(body: "🔥", deliveryState: .failed)),
            .standard
        )
    }

    // MARK: - Normalized Display Text vs Raw Body Preservation

    func testNormalizedDisplayTextPreservesRawBody() {
        let rawBody = " 😀  🔥 "
        let message = makeMessage(body: rawBody, kind: .channel)

        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(message: message), .multiMedium)
        XCTAssertEqual(EmojiOnlyMessageClassifier.normalizedDisplayText(for: message.body), "😀🔥")
        XCTAssertEqual(message.body, " 😀  🔥 ", "Raw message.body must never be mutated")

        let newlineSpaced = "\n\t👍🏽\u{00A0}\u{3000}🎉\n"
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(text: newlineSpaced), .multiMedium)
        XCTAssertEqual(EmojiOnlyMessageClassifier.normalizedDisplayText(for: newlineSpaced), "👍🏽🎉")
    }

    // MARK: - Dynamic Edit Transitions

    func testDynamicEditTransitions() {
        let original = makeMessage(body: "hello")
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(message: original), .standard)

        let editedToSingle = makeMessage(body: "🔥", editedAt: Date())
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(message: editedToSingle), .singleLarge)

        let editedToMulti = makeMessage(body: "🔥 🎉", editedAt: Date())
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(message: editedToMulti), .multiMedium)

        let editedToFour = makeMessage(body: "🔥 🔥 🔥 🔥", editedAt: Date())
        XCTAssertEqual(EmojiOnlyMessageClassifier.classify(message: editedToFour), .standard)
    }
}
