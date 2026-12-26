import Foundation
import XCTest
@testable import MumboCore

final class MentionsTests: XCTestCase {
    // MARK: - Codable Round-Trip & Backward Compatibility

    func testMumboMessageMentionFieldsRoundTripAndBackwardCompat() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let withMentions = MumboMessage(
            id: "msg-1",
            seq: 10,
            clientMsgID: "11111111-2222-3333-4444-555555555555",
            scope: .channel,
            channelID: "general",
            senderIdentity: "alice",
            senderDisplayName: "Alice",
            body: "Hi @bob and @all",
            mentionIdentities: ["bob"],
            mentionAll: true,
            createdAt: "2026-12-26T01:00:00Z"
        )
        let encoded = try encoder.encode(withMentions)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["mention_identities"] as? [String], ["bob"])
        XCTAssertEqual(json["mention_all"] as? Bool, true)
        let decoded = try decoder.decode(MumboMessage.self, from: encoded)
        XCTAssertEqual(decoded.mentionIdentities, ["bob"])
        XCTAssertEqual(decoded.mentionAll, true)

        // Older server payload omitting mention fields
        let legacyJSON = """
        {
          "id": "msg-legacy",
          "seq": 1,
          "client_msg_id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
          "scope": "channel",
          "channel_id": "general",
          "sender_identity": "alice",
          "body": "Hello",
          "format": "plain",
          "created_at": "2026-12-26T00:00:00Z"
        }
        """.data(using: .utf8)!
        let legacyDecoded = try decoder.decode(MumboMessage.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.mentionIdentities)
        XCTAssertNil(legacyDecoded.mentionAll)
    }

    func testCreateMessageRequestEncodesMentions() throws {
        let req = CreateMessageRequest(
            clientMsgID: "22222222-3333-4444-5555-666666666666",
            body: "@maya please check",
            mentionIdentities: ["maya"],
            mentionAll: false
        )
        let data = try JSONEncoder().encode(req)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["mention_identities"] as? [String], ["maya"])
        XCTAssertEqual(json["mention_all"] as? Bool, false)

        let plain = CreateMessageRequest(body: "No mentions")
        let plainDecoded = try JSONDecoder().decode(CreateMessageRequest.self, from: JSONEncoder().encode(plain))
        XCTAssertNil(plainDecoded.mentionIdentities)
        XCTAssertNil(plainDecoded.mentionAll)
    }

    func testChatMessageBackwardCompatAndReconciliation() throws {
        let legacyChatJSON = """
        {
          "id": "33333333-4444-5555-6666-777777777777",
          "senderID": "alice",
          "senderName": "Alice",
          "channelID": "root",
          "body": "Legacy cached message",
          "sentAt": 756864000
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(MumboChatMessage.self, from: legacyChatJSON)
        XCTAssertEqual(decoded.mentionIdentities, [])
        XCTAssertFalse(decoded.mentionAll)

        let optimistic = MumboChatMessage(
            clientMsgID: "44444444-5555-6666-7777-888888888888",
            senderID: "alice",
            senderName: "Alice",
            channelID: "lobby",
            body: "@bob @all check",
            deliveryState: .sending,
            kind: .channel,
            mentionIdentities: ["bob"],
            mentionAll: true
        )
        let serverAck = MumboMessage(
            id: "srv-1",
            seq: 42,
            clientMsgID: optimistic.clientMsgID,
            scope: .channel,
            channelID: "lobby",
            senderIdentity: "alice",
            senderDisplayName: "Alice",
            body: "@bob @all check",
            mentionIdentities: ["bob"],
            mentionAll: true,
            createdAt: "2026-12-26T02:00:00Z"
        )
        let reconciled = optimistic.reconciled(with: serverAck)
        XCTAssertEqual(reconciled.mentionIdentities, ["bob"])
        XCTAssertTrue(reconciled.mentionAll)

        // Direct message always coerces mentionAll to false
        let dm = MumboChatMessage(
            senderID: "alice",
            senderName: "Alice",
            recipientID: "bob",
            channelID: "lobby",
            body: "@all",
            kind: .directMessage,
            mentionIdentities: ["bob"],
            mentionAll: true
        )
        XCTAssertFalse(dm.mentionAll)
    }

    // MARK: - MumboMentionParser

    func testActiveQueryHandlesCJKSpacesAndExcludesEmails() {
        // Basic start of line
        let q1 = MumboMentionParser.activeQuery(in: "@ma", caretUTF16Offset: 3)
        XCTAssertEqual(q1?.query, "ma")
        XCTAssertEqual(q1?.tokenRangeUTF16, NSRange(location: 0, length: 3))

        // Immediately after CJK characters
        let cjkText = "你好@小明"
        let q2 = MumboMentionParser.activeQuery(in: cjkText, caretUTF16Offset: cjkText.utf16.count)
        XCTAssertEqual(q2?.query, "小明")

        // After whitespace following CJK
        let cjkSpace = "大家好 @all"
        let q3 = MumboMentionParser.activeQuery(in: cjkSpace, caretUTF16Offset: cjkSpace.utf16.count)
        XCTAssertEqual(q3?.query, "all")

        // Trailing space ends active query
        XCTAssertNil(MumboMentionParser.activeQuery(in: "@maya ", caretUTF16Offset: 6))

        // Email addresses must NOT trigger autocomplete
        XCTAssertNil(MumboMentionParser.activeQuery(in: "alice@example.com", caretUTF16Offset: 17))
        XCTAssertNil(MumboMentionParser.activeQuery(in: "contact foo.bar@baz", caretUTF16Offset: 19))
        XCTAssertNil(MumboMentionParser.activeQuery(in: "user_1@host", caretUTF16Offset: 11))

        // Emoji + surrogate pair UTF-16 offset safety
        let emojiText = "👋 @al"
        let q4 = MumboMentionParser.activeQuery(in: emojiText, caretUTF16Offset: emojiText.utf16.count)
        XCTAssertEqual(q4?.query, "al")
    }

    func testRankCandidatesChannelVsDMAndPriorityOrder() {
        let candidates = [
            MumboMentionCandidate(identity: "zoe", displayName: "Zoe", isInActiveChannel: false, isOnline: false),
            MumboMentionCandidate(identity: "noah", displayName: "Noah", isInActiveChannel: false, isOnline: true),
            MumboMentionCandidate(identity: "maya", displayName: "Maya", alias: "设计主管", isInActiveChannel: true, isOnline: true),
            MumboMentionCandidate(identity: "alex", displayName: "Alex", isInActiveChannel: true, isOnline: true)
        ]

        // Channel mode pins @all first, then channel participants, then online, then offline
        let channelRanked = MumboMentionParser.rankCandidates(
            candidates,
            query: "",
            isDirectMessage: false,
            allDisplayName: "All"
        )
        XCTAssertEqual(channelRanked.map(\.identity), ["all", "alex", "maya", "noah", "zoe"])
        XCTAssertTrue(channelRanked[0].isAll)

        // DM mode strictly hides @all
        let dmRanked = MumboMentionParser.rankCandidates(
            candidates,
            query: "all",
            isDirectMessage: true
        )
        XCTAssertFalse(dmRanked.contains(where: \.isAll))

        // Alias match (case-insensitive / CJK)
        let aliasMatch = MumboMentionParser.rankCandidates(
            candidates,
            query: "设计",
            isDirectMessage: false
        )
        XCTAssertEqual(aliasMatch.map(\.identity), ["maya"])
    }

    func testReplaceActiveQueryAndExtractMentions() throws {
        let text = "麻烦@ma看下这个"
        let query = try XCTUnwrap(MumboMentionParser.activeQuery(in: text, caretUTF16Offset: ("麻烦@ma" as NSString).length))
        let candidate = MumboMentionCandidate(identity: "maya", displayName: "Maya", isInActiveChannel: true, isOnline: true)
        let replaced = MumboMentionParser.replaceActiveQuery(query, in: text, with: candidate)
        XCTAssertEqual(replaced.text, "麻烦@maya 看下这个")
        XCTAssertEqual(replaced.newCaretUTF16Offset, ("麻烦@maya " as NSString).length)

        // Extract deduplicates and respects DM mentionAll == false
        let extractedChannel = MumboMentionParser.extractMentions(
            from: "Hi @maya @all @maya email foo@bar.com",
            selectedIdentities: ["maya", "removed_user"],
            knownCandidates: [candidate],
            isDirectMessage: false
        )
        XCTAssertEqual(extractedChannel.mentionIdentities, ["maya"])
        XCTAssertTrue(extractedChannel.mentionAll)

        let extractedDM = MumboMentionParser.extractMentions(
            from: "Hi @maya @all @所有人",
            selectedIdentities: ["maya"],
            knownCandidates: [candidate],
            isDirectMessage: true
        )
        XCTAssertEqual(extractedDM.mentionIdentities, ["maya"])
        XCTAssertFalse(extractedDM.mentionAll)
    }

    func testSegmentsPreservesEmailsAndMarksSelf() {
        let segs = MumboMentionParser.segments(
            for: "Hi @maya and @all mail alice@example.com",
            mentionIdentities: ["maya"],
            mentionAll: true,
            localIdentity: "maya",
            candidateNamesByID: ["maya": "Maya Lin"],
            isDirectMessage: false,
            allDisplayLabel: "all"
        )
        XCTAssertEqual(
            segs,
            [
                .text("Hi "),
                .mentionUser(identity: "maya", label: "@Maya Lin", isSelf: true),
                .text(" and "),
                .mentionAll(label: "@all"),
                .text(" mail alice@example.com")
            ]
        )
    }

    // MARK: - Unread Mention Counter & Notification Preference Gating

    func testUnreadTrackerChannelMentionLifecycle() {
        var tracker = MumboUnreadTracker()
        tracker.recordChannelMention(channelID: "ch-1", isFocused: false, isFromSelf: false, isIgnored: false)
        tracker.recordChannelMention(channelID: "ch-1", isFocused: false, isFromSelf: true, isIgnored: false)
        tracker.recordChannelMention(channelID: "ch-1", isFocused: false, isFromSelf: false, isIgnored: true)
        tracker.recordChannelMention(channelID: "ch-1", isFocused: true, isFromSelf: false, isIgnored: false)
        tracker.recordChannelMention(channelID: "ch-1", isFocused: false, isFromSelf: false, isIgnored: false)
        XCTAssertEqual(tracker.mentionCount(forChannel: "ch-1"), 2)

        tracker.clearChannel("ch-1")
        XCTAssertEqual(tracker.mentionCount(forChannel: "ch-1"), 0)

        tracker.recordChannelMention(channelID: "ch-2", isFocused: false, isFromSelf: false, isIgnored: false)
        tracker.reset()
        XCTAssertTrue(tracker.channelMentionCounts.isEmpty)
    }

    func testChatMentionPreferenceDefaultsTrueAndBackwardDecodes() throws {
        XCTAssertTrue(MumboNotificationPreferences.defaults.chatMention)

        // Legacy JSON missing chatMention key must decode with chatMention == true
        let legacyJSON = """
        {
          "userJoinedChannel": false,
          "userLeftChannel": false,
          "userJoinedServer": false,
          "userLeftServer": false,
          "channelMessage": false,
          "directMessage": false,
          "serverDisconnected": false,
          "mutedOrDeafenedByAdmin": false
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(MumboNotificationPreferences.self, from: legacyJSON)
        XCTAssertTrue(decoded.chatMention)
        XCTAssertTrue(decoded.hasAnyEnabled)

        XCTAssertTrue(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: true,
            isFromSelf: false,
            isIgnored: false,
            isMentioningSelf: true
        ))
        XCTAssertFalse(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: false,
            isFromSelf: false,
            isIgnored: false,
            isMentioningSelf: true
        ))
        XCTAssertFalse(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: true,
            isFromSelf: true,
            isIgnored: false,
            isMentioningSelf: true
        ))
        XCTAssertFalse(MumboMentionParser.shouldNotifyMention(
            notificationsEnabled: true,
            chatMentionEnabled: true,
            isFromSelf: false,
            isIgnored: true,
            isMentioningSelf: true
        ))
    }
}
