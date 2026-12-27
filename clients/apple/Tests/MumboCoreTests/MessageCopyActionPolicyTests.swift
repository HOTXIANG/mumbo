import Foundation
import Testing
@testable import MumboCore

struct MessageCopyActionPolicyTests {
    private func makeMessage(
        body: String,
        kind: MumboChatMessage.Kind = .channel,
        deletedAt: Date? = nil
    ) -> MumboChatMessage {
        MumboChatMessage(
            serverMessageID: "srv-msg-863",
            senderID: "maya",
            senderName: "Maya",
            channelID: "studio-lobby",
            body: body,
            deliveryState: .sent,
            kind: kind,
            deletedAt: deletedAt
        )
    }

    @Test("Resolves none for system events, deleted tombstones, and empty bodies")
    func nonCopyableStatesReturnNone() {
        #expect(MumboMessageCopyAction.resolve(isSystemEvent: true, isDeleted: false, fullBody: "Maya joined", selectedText: "Maya") == .none)
        #expect(MumboMessageCopyAction.resolve(isSystemEvent: false, isDeleted: true, fullBody: "secret", selectedText: "sec") == .none)
        #expect(MumboMessageCopyAction.resolve(isSystemEvent: false, isDeleted: false, fullBody: "", selectedText: "anything") == .none)
        #expect(MumboMessageCopyAction.resolve(for: makeMessage(body: "System note", kind: .systemEvent), selectedText: "note") == .none)
        #expect(MumboMessageCopyAction.resolve(for: makeMessage(body: "Deleted", deletedAt: Date()), selectedText: "Del") == .none)
        #expect(MumboMessageCopyAction.resolve(for: makeMessage(body: ""), selectedText: nil) == .none)
        #expect(MumboMessageCopyAction.none.payload == nil)
        #expect(MumboMessageCopyAction.none.localizationKey == nil)
    }

    @Test("Resolves full message copy when selection is nil or empty")
    func emptyOrNilSelectionCopiesFullMessage() {
        let full = "Hello **world** https://example.com"
        let nilAction = MumboMessageCopyAction.resolve(
            isSystemEvent: false,
            isDeleted: false,
            fullBody: full,
            selectedText: nil
        )
        #expect(nilAction == .copyFullMessage(full))
        #expect(nilAction.payload == full)
        #expect(nilAction.localizationKey == "Copy")

        let emptyAction = MumboMessageCopyAction.resolve(
            isSystemEvent: false,
            isDeleted: false,
            fullBody: full,
            selectedText: ""
        )
        #expect(emptyAction == .copyFullMessage(full))
        #expect(emptyAction.payload == full)
        #expect(emptyAction.localizationKey == "Copy")
    }

    @Test("Resolves selected substring copy when selection is non-empty")
    func nonEmptySelectionCopiesSelectedText() {
        let action = MumboMessageCopyAction.resolve(
            for: makeMessage(body: "Hello **world** from Mumbo"),
            selectedText: "world"
        )
        #expect(action == .copySelectedText("world"))
        #expect(action.payload == "world")
        #expect(action.localizationKey == "Copy Selected Text")

        let whitespaceSelection = MumboMessageCopyAction.resolve(
            for: makeMessage(body: "A B"),
            selectedText: " "
        )
        #expect(whitespaceSelection == .copySelectedText(" "))
    }

    @Test("Handles emoji-only messages and raw body fallback")
    func emojiMessages() {
        let emojiMsg = makeMessage(body: "🎉🔥")
        #expect(MumboMessageCopyAction.resolve(for: emojiMsg, selectedText: nil) == .copyFullMessage("🎉🔥"))
        #expect(MumboMessageCopyAction.resolve(for: emojiMsg, selectedText: "🎉") == .copySelectedText("🎉"))
    }

    @Test("Extracts UTF-16 ranges safely with clamping and invalid range rejection")
    func utf16RangeSafety() {
        let sample = "Hi 😀 中文!"
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 0, length: 2)) == "Hi")
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 3, length: 2)) == "😀")
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 6, length: 2)) == "中文")
        // Out-of-bounds trailing length clamps cleanly to the end of the string.
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 6, length: 999)) == "中文!")
        // Invalid ranges never crash or emit unpaired UTF-16 surrogates.
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: NSNotFound, length: 2)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: -1, length: 2)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 0, length: 0)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 50, length: 2)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: Int.max, length: 1)) == nil)
        // Splitting the surrogate pair of 😀 (UTF-16 indices 3 and 4) returns nil safely.
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 3, length: 1)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: sample, utf16Range: NSRange(location: 4, length: 1)) == nil)
        #expect(MumboMessageCopyAction.selectedSubstring(in: "", utf16Range: NSRange(location: 0, length: 1)) == nil)
    }

    @Test("Re-resolving tracks live selection extension and replacement without stale payloads")
    func liveSelectionExtensionAndReplacement() {
        let message = makeMessage(body: "foo bar baz")
        #expect(MumboMessageCopyAction.resolve(for: message, selectedText: nil) == .copyFullMessage("foo bar baz"))
        #expect(MumboMessageCopyAction.resolve(for: message, selectedText: "foo") == .copySelectedText("foo"))
        #expect(MumboMessageCopyAction.resolve(for: message, selectedText: "foo bar") == .copySelectedText("foo bar"))
        #expect(MumboMessageCopyAction.resolve(for: message, selectedText: "baz") == .copySelectedText("baz"))
        #expect(MumboMessageCopyAction.resolve(for: message, selectedText: "") == .copyFullMessage("foo bar baz"))
    }
}
