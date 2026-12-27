import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

#if os(macOS)
import AppKit
#else
import UIKit
#endif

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

    func testUnreadBadgeColorContrastPaddingCapAndBackButtonUnchanged() {
        let fill = Self.sRGBComponents(of: MumboDirectMessageUIStyle.unreadBadgeFill)
        let foreground = Self.sRGBComponents(of: MumboDirectMessageUIStyle.unreadBadgeForeground)

        XCTAssertEqual(fill.r, 215.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(fill.g, 0.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(fill.b, 21.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(foreground.r, 1.0, accuracy: 0.001)
        XCTAssertEqual(foreground.g, 1.0, accuracy: 0.001)
        XCTAssertEqual(foreground.b, 1.0, accuracy: 0.001)

        let contrast = Self.wcagContrastRatio(foreground, fill)
        XCTAssertGreaterThanOrEqual(contrast, 4.5)
        XCTAssertEqual(contrast, 5.38, accuracy: 0.02)

        for singleDigit in 1...9 {
            XCTAssertEqual(MumboDirectMessageUIStyle.badgeHorizontalPadding(for: singleDigit), 0)
            XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: singleDigit), "\(singleDigit)")
        }
        XCTAssertEqual(MumboDirectMessageUIStyle.badgeHorizontalPadding(for: 10), 5)
        XCTAssertEqual(MumboDirectMessageUIStyle.badgeHorizontalPadding(for: 99), 5)
        XCTAssertEqual(MumboDirectMessageUIStyle.badgeHorizontalPadding(for: 100), 5)
        XCTAssertEqual(MumboDirectMessageUIStyle.badgeHorizontalPadding(for: 101), 5)
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 10), "10")
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 99), "99")
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 100), "99+")
        XCTAssertEqual(MumboDirectMessagePolicy.cappedBadgeText(for: 101), "99+")

        // Ensure "Back to #<Channel>" interactive colors remain Blue-700 (Light) / Blue-300 (Dark).
        let backLight = Self.sRGBComponents(of: MumboDirectMessageUIStyle.backButtonForeground(for: .light))
        let backDark = Self.sRGBComponents(of: MumboDirectMessageUIStyle.backButtonForeground(for: .dark))
        XCTAssertEqual(backLight.r, 29.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backLight.g, 78.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backLight.b, 216.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backDark.r, 147.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backDark.g, 197.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backDark.b, 253.0 / 255.0, accuracy: 0.001)
    }

    @MainActor
    func testUnreadBadgeViewRendersPositiveCountsAndHidesNonPositive() {
        for hiddenCount in [-1, 0] {
            let renderer = ImageRenderer(content: MumboDirectMessageBadgeView(count: hiddenCount))
            XCTAssertNil(renderer.cgImage, "Badge with count \(hiddenCount) should render nothing")
        }

        for visibleCount in [1, 9, 10, 99, 100] {
            let renderer = ImageRenderer(content: MumboDirectMessageBadgeView(count: visibleCount))
            renderer.scale = 1
            let image = renderer.cgImage
            XCTAssertNotNil(image, "Badge with count \(visibleCount) should render visibly")
            if let image {
                if visibleCount < 10 {
                    XCTAssertEqual(image.width, 18)
                    XCTAssertEqual(image.height, 18)
                } else {
                    XCTAssertGreaterThan(image.width, 18)
                    XCTAssertEqual(image.height, 18)
                }
            }
        }
    }

    private static func sRGBComponents(of color: Color) -> (r: Double, g: Double, b: Double) {
        #if os(macOS)
        let nsColor = NSColor(color).usingColorSpace(.sRGB)!
        return (Double(nsColor.redComponent), Double(nsColor.greenComponent), Double(nsColor.blueComponent))
        #else
        let uiColor = UIColor(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        uiColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #endif
    }

    private static func relativeLuminance(_ c: (r: Double, g: Double, b: Double)) -> Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(c.r) + 0.7152 * linearize(c.g) + 0.0722 * linearize(c.b)
    }

    private static func wcagContrastRatio(
        _ lhs: (r: Double, g: Double, b: Double),
        _ rhs: (r: Double, g: Double, b: Double)
    ) -> Double {
        let l1 = relativeLuminance(lhs)
        let l2 = relativeLuminance(rhs)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
