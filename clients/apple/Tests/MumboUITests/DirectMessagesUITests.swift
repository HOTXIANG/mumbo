import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

final class DirectMessagesUITests: XCTestCase {
    func testCandidateListFiltersQueryExcludesSelfAndFlagsIgnored() {
        let presence: [PresenceParticipant] = [
            PresenceParticipant(identity: "you", displayName: "Jordan", channelID: "root", roomName: "room-root", joinedAt: "2026-12-26T00:00:00Z"),
            PresenceParticipant(identity: "maya", displayName: "Maya Chen", channelID: "design", roomName: "room-design", joinedAt: "2026-12-26T00:00:00Z"),
            PresenceParticipant(identity: "troll", displayName: "Spam Bot", channelID: "root", roomName: "room-root", joinedAt: "2026-12-26T00:00:00Z")
        ]
        let channelParticipants: [MumboParticipant] = [
            MumboParticipant(id: "you", displayName: "Jordan", channelID: "root", isSelf: true),
            MumboParticipant(id: "alex", displayName: "Alex Rivera", channelID: "root", isSelf: false)
        ]
        let existing: [MumboDirectConversation] = [
            MumboDirectConversation(
                peerIdentity: "noah",
                peerDisplayName: "Noah Park",
                lastMessageID: "dm-1",
                lastMessageSeq: 1,
                lastMessagePreview: "See you tomorrow",
                lastMessageSenderIdentity: "noah",
                lastMessageAt: "2026-12-25T10:00:00Z",
                unreadCount: 2
            )
        ]

        let all = MumboDirectMessageCandidate.buildList(
            presenceParticipants: presence,
            channelParticipants: channelParticipants,
            existingConversations: existing,
            localIdentity: "you",
            ignoredIDs: ["troll"]
        )
        XCTAssertFalse(all.contains { $0.identity == "you" })
        XCTAssertEqual(all.map(\.identity), ["alex", "maya", "troll", "noah"])
        XCTAssertTrue(all.first(where: { $0.identity == "troll" })?.isIgnored ?? false)
        XCTAssertFalse(all.first(where: { $0.identity == "noah" })?.isOnline ?? true)

        let filtered = MumboDirectMessageCandidate.buildList(
            presenceParticipants: presence,
            channelParticipants: channelParticipants,
            existingConversations: existing,
            localIdentity: "you",
            query: "chen"
        )
        XCTAssertEqual(filtered.map(\.identity), ["maya"])
    }

    func testTotalUnreadCountAndRelativeTimestampFormatting() {
        let conversations = [
            MumboDirectConversation(
                peerIdentity: "maya",
                peerDisplayName: "Maya",
                lastMessageID: "1",
                lastMessageSeq: 1,
                lastMessagePreview: "Hey",
                lastMessageSenderIdentity: "maya",
                lastMessageAt: "2026-12-26T02:00:00Z",
                unreadCount: 3
            ),
            MumboDirectConversation(
                peerIdentity: "alex",
                peerDisplayName: "Alex",
                lastMessageID: "2",
                lastMessageSeq: 2,
                lastMessagePreview: "Ready",
                lastMessageSenderIdentity: "alex",
                lastMessageAt: "2026-12-26T01:00:00Z",
                unreadCount: 98
            )
        ]
        XCTAssertEqual(MumboDirectMessageUIStyle.totalUnreadCount(for: conversations), 101)
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 101), "99+")

        let now = Date(timeIntervalSince1970: 1_766_714_400)
        XCTAssertEqual(MumboDirectMessageUIStyle.relativeTimestamp(from: now.addingTimeInterval(-15), now: now), "now")
        XCTAssertEqual(MumboDirectMessageUIStyle.relativeTimestamp(from: now.addingTimeInterval(-180), now: now), "3m")
        XCTAssertEqual(MumboDirectMessageUIStyle.relativeTimestamp(from: now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(MumboDirectMessageUIStyle.relativeTimestamp(from: now.addingTimeInterval(-172_800), now: now), "2d")
    }

    func testDMAutocompleteStrictlyHidesAllToken() {
        let candidates = [
            MumboMentionCandidate(identity: "maya", displayName: "Maya Chen", isOnline: true),
            MumboMentionCandidate(identity: "alex", displayName: "Alex Rivera", isOnline: true)
        ]
        let channelResults = MumboMentionParser.rankCandidates(
            candidates,
            query: "",
            isDirectMessage: false,
            allDisplayName: "all"
        )
        let dmResults = MumboMentionParser.rankCandidates(
            candidates,
            query: "",
            isDirectMessage: true,
            allDisplayName: "all"
        )
        XCTAssertTrue(channelResults.contains { $0.isAll })
        XCTAssertFalse(dmResults.contains { $0.isAll })

        let extracted = MumboMentionParser.extractMentions(
            from: "Hi @all and @maya",
            selectedIdentities: ["maya"],
            knownCandidates: candidates,
            isDirectMessage: true
        )
        XCTAssertFalse(extracted.mentionAll)
        XCTAssertEqual(extracted.mentionIdentities, ["maya"])
    }

    @MainActor
    func testDirectMessageHeaderBackCallbackAndSectionViewsInstantiateCleanly() {
        var didTapBack = false
        let header = MumboDirectMessageHeaderView(
            peerIdentity: "maya",
            displayName: "Maya Chen",
            channelName: "Studio-Lobby",
            isOnline: true,
            onBackToChannel: { didTapBack = true }
        )
        header.onBackToChannel()
        XCTAssertTrue(didTapBack)

        let section = MumboDirectMessageSectionView(
            conversations: [
                MumboDirectConversation(
                    peerIdentity: "maya",
                    peerDisplayName: "Maya Chen",
                    lastMessageID: "1",
                    lastMessageSeq: 1,
                    lastMessagePreview: "Check the new mix",
                    lastMessageSenderIdentity: "maya",
                    lastMessageAt: "2026-12-26T02:00:00Z",
                    unreadCount: 2
                )
            ],
            onlineParticipantIDs: ["maya"],
            selectedPeerIdentity: nil,
            localIdentity: "you",
            isExpanded: .constant(false),
            onSelectConversation: { _ in },
            onStartNewDirectMessage: { _ in }
        )
        XCTAssertNotNil(section.body)

        // Ensure MessagesView in dedicated DM mode instantiates with Back callback.
        let channel = MumboChannel(
            id: "studio",
            parentID: nil,
            name: "Studio-Lobby",
            description: "",
            roomName: "room-studio",
            createdAt: "2026-12-26T00:00:00Z"
        )
        let view = MessagesView(
            channel: channel,
            messages: [],
            isJoined: true,
            localIdentity: "you",
            directMessageTarget: .init(identity: "maya", displayName: "Maya Chen"),
            onClearDirectMessageTarget: { didTapBack = true },
            onSendMessage: { _ in true }
        )
        XCTAssertNotNil(view.body)
    }
}
