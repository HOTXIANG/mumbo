import MumboCore
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Design tokens and WCAG-verified color constants for the Apple-first
/// 1:1 Direct Messages sidebar inbox, `+` New DM picker, and dedicated DM thread header.
public enum MumboDirectMessageUIStyle {
    public static let sectionHeaderHeight: CGFloat = 28
    public static let rowCornerRadius: CGFloat = 10
    public static let rowHorizontalPadding: CGFloat = 8
    public static let rowVerticalPadding: CGFloat = 6
    public static let rowAvatarSize: CGFloat = 32
    public static let headerAvatarSize: CGFloat = 30
    public static let headerHeight: CGFloat = 52
    public static let headerHorizontalPadding: CGFloat = 14
    public static let headerVerticalPadding: CGFloat = 10
    public static let onlineDotSize: CGFloat = 8
    public static let onlineDotBorderWidth: CGFloat = 1.5
    public static let badgeMinWidth: CGFloat = 18
    public static let badgeHeight: CGFloat = 18
    public static let badgeFontSize: CGFloat = 10
    public static let badgeSingleDigitHorizontalPadding: CGFloat = 0
    public static let badgeMultiDigitHorizontalPadding: CGFloat = 5
    public static let pickerWidth: CGFloat = 280
    public static let pickerMaxHeight: CGFloat = 340
    public static let pickerAvatarSize: CGFloat = 28
    public static let pickerRowHeight: CGFloat = 44
    public static let backButtonHeight: CGFloat = 28
    public static let backButtonHorizontalPadding: CGFloat = 11
    public static let emptyStateAvatarSize: CGFloat = 56
    public static let guestBannerCornerRadius: CGFloat = 12
    public static let guestBannerHorizontalPadding: CGFloat = 12
    public static let guestBannerVerticalPadding: CGFloat = 8

    public static func guestBannerBackground(for colorScheme: ColorScheme) -> Color {
        backButtonForeground(for: colorScheme).opacity(colorScheme == .dark ? 0.14 : 0.08)
    }

    public static func guestBannerBorder(for colorScheme: ColorScheme) -> Color {
        backButtonForeground(for: colorScheme).opacity(colorScheme == .dark ? 0.34 : 0.24)
    }

    /// Accessible Apple red (`#D70015`, `rgb(215, 0, 21)`) with pure white text = **5.38:1**
    /// WCAG AA contrast in Light & Dark modes, matching channel unread badges.
    public static let unreadBadgeFill = Color(red: 215.0 / 255.0, green: 0.0 / 255.0, blue: 21.0 / 255.0)
    public static let unreadBadgeForeground = Color.white

    /// Single-digit counts (`1`–`9`) use `0 pt` horizontal padding (`18 × 18 pt` circle);
    /// multi-digit and capped counts (`10`–`99+`) use `5 pt`, matching `ChannelTreeView`.
    public static func badgeHorizontalPadding(for count: Int) -> CGFloat {
        count < 10 ? badgeSingleDigitHorizontalPadding : badgeMultiDigitHorizontalPadding
    }

    /// Blue-700 (`#1D4ED8`) Light / Blue-300 (`#93C5FD`) Dark for high-contrast interactive accents.
    public static func backButtonForeground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 147.0 / 255.0, green: 197.0 / 255.0, blue: 253.0 / 255.0)
            : Color(red: 29.0 / 255.0, green: 78.0 / 255.0, blue: 216.0 / 255.0)
    }

    public static func selectedRowFill(for colorScheme: ColorScheme) -> Color {
        Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.14)
    }

    public static var platformSurfaceBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    /// Compact relative timestamp for sidebar DM conversation rows.
    public static func relativeTimestamp(from iso8601: String, now: Date = Date()) -> String {
        guard let date = MumboChatMessage.parseISO8601Date(iso8601) else {
            return ""
        }
        return relativeTimestamp(from: date, now: now)
    }

    public static func relativeTimestamp(from date: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 {
            return "now"
        }
        let minutes = elapsed / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        let days = hours / 24
        if days < 7 {
            return "\(days)d"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }

    /// Total unread DM count computed client-side from conversation summaries.
    public static func totalUnreadCount(for conversations: [MumboDirectConversation]) -> Int {
        conversations.reduce(0) { $0 + max(0, $1.unreadCount) }
    }
}

/// Pure display helpers preventing raw `usr_...` account IDs from leaking into DM UI chrome.
public enum MumboDirectMessageDisplayLogic {
    /// Returns a display-safe handle without leading `@`, or `nil` when `identity` is empty or starts with `usr_`.
    public static func formattedHandle(for identity: String, username: String? = nil) -> String? {
        MumboResolvedIdentitySummary.resolveHandle(username: username, userID: identity)
    }

    public static func resolvedDisplayTitle(
        peerIdentity: String,
        peerDisplayName: String?,
        knownDisplayName: String? = nil
    ) -> String {
        if let override = knownDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           !override.hasPrefix("usr_") {
            return override
        }
        return MumboResolvedIdentitySummary.resolveDisplayLabel(
            displayName: peerDisplayName,
            username: nil,
            userID: peerIdentity,
            isGuest: !peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("usr_")
        )
    }
}

/// Candidate entry shown in the `+` New Direct Message picker.
public struct MumboDirectMessageCandidate: Identifiable, Equatable, Sendable {
    public var id: String { identity }
    public let identity: String
    public let displayName: String
    public let isOnline: Bool
    public let isIgnored: Bool
    public let hasAvatar: Bool
    public let avatarETag: String?

    public init(
        identity: String,
        displayName: String,
        isOnline: Bool = false,
        isIgnored: Bool = false,
        hasAvatar: Bool = false,
        avatarETag: String? = nil
    ) {
        self.identity = identity
        self.displayName = displayName
        self.isOnline = isOnline
        self.isIgnored = isIgnored
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }

    /// Deduplicates online presence, channel participants, and existing conversations,
    /// strictly excluding `localIdentity` and filtering by case-insensitive `query`.
    public static func buildList(
        presenceParticipants: [PresenceParticipant],
        channelParticipants: [MumboParticipant],
        existingConversations: [MumboDirectConversation] = [],
        localIdentity: String?,
        ignoredIDs: Set<String> = [],
        query: String = ""
    ) -> [MumboDirectMessageCandidate] {
        let trimmedLocal = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var map: [String: MumboDirectMessageCandidate] = [:]

        for p in presenceParticipants {
            let id = p.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != trimmedLocal else { continue }
            let resolvedName = MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
                peerIdentity: id,
                peerDisplayName: p.displayName
            )
            map[id] = MumboDirectMessageCandidate(
                identity: id,
                displayName: resolvedName,
                isOnline: true,
                isIgnored: ignoredIDs.contains(id)
            )
        }

        for p in channelParticipants {
            let id = p.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !p.isSelf, id != trimmedLocal else { continue }
            let existing = map[id]
            let resolvedName = MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
                peerIdentity: id,
                peerDisplayName: p.displayName,
                knownDisplayName: existing?.displayName
            )
            map[id] = MumboDirectMessageCandidate(
                identity: id,
                displayName: resolvedName,
                isOnline: true,
                isIgnored: ignoredIDs.contains(id),
                hasAvatar: existing?.hasAvatar ?? false,
                avatarETag: existing?.avatarETag
            )
        }

        for conv in existingConversations {
            let id = conv.peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != trimmedLocal else { continue }
            if map[id] == nil {
                map[id] = MumboDirectMessageCandidate(
                    identity: id,
                    displayName: conv.resolvedDisplayName,
                    isOnline: false,
                    isIgnored: ignoredIDs.contains(id),
                    hasAvatar: conv.peerHasAvatar ?? false,
                    avatarETag: conv.peerAvatarETag
                )
            }
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = map.values.filter { candidate in
            guard !trimmedQuery.isEmpty else { return true }
            return candidate.displayName.lowercased().contains(trimmedQuery)
                || candidate.identity.lowercased().contains(trimmedQuery)
        }

        return filtered.sorted { lhs, rhs in
            if lhs.isOnline != rhs.isOnline {
                return lhs.isOnline && !rhs.isOnline
            }
            if lhs.isIgnored != rhs.isIgnored {
                return !lhs.isIgnored && rhs.isIgnored
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.identity < rhs.identity
        }
    }
}

/// High-contrast capsule badge for unread DM counts (`99+` cap).
public struct MumboDirectMessageBadgeView: View {
    public let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(count: Int) {
        self.count = count
    }

    private var accessibilityText: String {
        if count == 1 {
            return String(localized: "1 unread direct message")
        }
        return String(format: String(localized: "%lld unread direct messages"), Int64(count))
    }

    public var body: some View {
        if count > 0 {
            Text(MumboDirectMessagePolicy.cappedBadgeText(for: count))
                .font(.system(size: MumboDirectMessageUIStyle.badgeFontSize, weight: .bold).monospacedDigit())
                .foregroundStyle(MumboDirectMessageUIStyle.unreadBadgeForeground)
                .contentTransition(.numericText())
                .padding(.horizontal, MumboDirectMessageUIStyle.badgeHorizontalPadding(for: count))
                .frame(
                    minWidth: MumboDirectMessageUIStyle.badgeMinWidth,
                    minHeight: MumboDirectMessageUIStyle.badgeHeight
                )
                .background(MumboDirectMessageUIStyle.unreadBadgeFill, in: Capsule())
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: count)
                .accessibilityLabel(Text(accessibilityText))
        }
    }
}

/// Circular user avatar with optional bottom-trailing online status dot.
public struct MumboDirectAvatarWithPresenceView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let userID: String
    public let displayName: String
    public let size: CGFloat
    public let isOnline: Bool
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let versionKey: String?
    public let loadAvatar: ((String, String?) async throws -> Data?)?

    public init(
        userID: String,
        displayName: String,
        size: CGFloat,
        isOnline: Bool,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        versionKey: String? = nil,
        loadAvatar: ((String, String?) async throws -> Data?)? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.size = size
        self.isOnline = isOnline
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.versionKey = versionKey
        self.loadAvatar = loadAvatar
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            MumboAvatarView(
                userID: userID,
                displayName: displayName,
                size: size,
                serverKey: serverKey,
                identity: localIdentity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: versionKey,
                usesInitialFallback: true,
                loadAvatar: loadAvatar
            )
            if isOnline {
                Circle()
                    .fill(Color.green)
                    .frame(
                        width: MumboDirectMessageUIStyle.onlineDotSize,
                        height: MumboDirectMessageUIStyle.onlineDotSize
                    )
                    .overlay {
                        Circle()
                            .strokeBorder(
                                MumboDirectMessageUIStyle.platformSurfaceBackground,
                                lineWidth: MumboDirectMessageUIStyle.onlineDotBorderWidth
                            )
                    }
                    .offset(x: 1, y: 1)
                    .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    .accessibilityHidden(true)
            }
        }
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: isOnline)
        .frame(width: size, height: size)
    }
}

/// Collapsible sidebar **Direct Messages / 私信** section with `+` New DM picker.
public struct MumboDirectMessageSectionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let conversations: [MumboDirectConversation]
    public let onlineParticipantIDs: Set<String>
    public let candidateParticipants: [MumboDirectMessageCandidate]
    public let selectedPeerIdentity: String?
    public let localIdentity: String
    public let socialPreferences: [String: ParticipantSocialPreference]
    public let serverKey: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    public let onSelectConversation: (MumboDirectConversation) -> Void
    public let onStartNewDirectMessage: (MumboDirectMessageCandidate) -> Void
    public let onExpandSection: (() -> Void)?

    @Binding public var isExpanded: Bool
    @State private var isNewDMPickerPresented: Bool = false

    public init(
        conversations: [MumboDirectConversation],
        onlineParticipantIDs: Set<String> = [],
        candidateParticipants: [MumboDirectMessageCandidate] = [],
        selectedPeerIdentity: String? = nil,
        localIdentity: String = "",
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        serverKey: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        isExpanded: Binding<Bool>,
        onLoadUserAvatar: ((String, String?) async throws -> Data?)? = nil,
        onSelectConversation: @escaping (MumboDirectConversation) -> Void,
        onStartNewDirectMessage: @escaping (MumboDirectMessageCandidate) -> Void,
        onExpandSection: (() -> Void)? = nil
    ) {
        self.conversations = conversations
        self.onlineParticipantIDs = onlineParticipantIDs
        self.candidateParticipants = candidateParticipants
        self.selectedPeerIdentity = selectedPeerIdentity
        self.localIdentity = localIdentity
        self.socialPreferences = socialPreferences
        self.serverKey = serverKey
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self._isExpanded = isExpanded
        self.onLoadUserAvatar = onLoadUserAvatar
        self.onSelectConversation = onSelectConversation
        self.onStartNewDirectMessage = onStartNewDirectMessage
        self.onExpandSection = onExpandSection
    }

    private var totalUnread: Int {
        MumboDirectMessageUIStyle.totalUnreadCount(for: conversations)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    let next = !isExpanded
                    withAnimation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion)) {
                        isExpanded = next
                    }
                    if next {
                        onExpandSection?()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(
                                .degrees(MumboMotionTokens.disclosureChevronDegrees(isExpanded: isExpanded))
                            )
                            .animation(
                                MumboMotionTokens.interactivePress(reduceMotion: reduceMotion),
                                value: isExpanded
                            )
                            .frame(width: 10)
                        Text(String(localized: "Direct Messages"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(localized: "Direct Messages")))
                .accessibilityHint(
                    Text(
                        isExpanded
                            ? String(localized: "Collapse direct messages")
                            : String(localized: "Open direct messages")
                    )
                )

                ZStack {
                    if !isExpanded && totalUnread > 0 {
                        MumboDirectMessageBadgeView(count: totalUnread)
                            .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: !isExpanded && totalUnread > 0)
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: totalUnread)

                Button {
                    isNewDMPickerPresented = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(localized: "New Direct Message")))
                .popover(
                    isPresented: $isNewDMPickerPresented,
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .trailing
                ) {
                    MumboNewDirectMessagePickerView(
                        candidates: candidateParticipants,
                        serverKey: serverKey,
                        localIdentity: localIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        avatarVersionsByID: avatarVersionsByID,
                        onLoadUserAvatar: onLoadUserAvatar,
                        onSelectCandidate: { candidate in
                            isNewDMPickerPresented = false
                            isExpanded = true
                            onStartNewDirectMessage(candidate)
                        }
                    )
                }
            }
            .padding(.horizontal, MumboDirectMessageUIStyle.rowHorizontalPadding)
            .frame(minHeight: MumboDirectMessageUIStyle.sectionHeaderHeight)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if conversations.isEmpty {
                        Text(String(localized: "No direct messages yet"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, MumboDirectMessageUIStyle.rowHorizontalPadding + 4)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(conversations) { conversation in
                            let isSelected = (selectedPeerIdentity == conversation.peerIdentity)
                            let isOnline = onlineParticipantIDs.contains(conversation.peerIdentity)
                            let customNote = socialPreferences[conversation.peerIdentity]?.note
                            let knownName = candidateParticipants.first(where: { $0.identity == conversation.peerIdentity })?.displayName
                            MumboDirectConversationRowView(
                                conversation: conversation,
                                resolvedDisplayNameOverride: knownName,
                                isOnline: isOnline,
                                isSelected: isSelected,
                                localIdentity: localIdentity,
                                customNote: customNote,
                                serverKey: serverKey,
                                sessionScopeGeneration: sessionScopeGeneration,
                                avatarVersionKey: avatarVersionsByID[conversation.peerIdentity] ?? conversation.peerAvatarETag,
                                onLoadAvatar: onLoadUserAvatar,
                                onSelect: {
                                    onSelectConversation(conversation)
                                }
                            )
                        }
                    }
                }
                .transition(MumboMotionTokens.disclosureTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: isExpanded)
    }
}

/// Single sidebar DM inbox conversation row.
public struct MumboDirectConversationRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let conversation: MumboDirectConversation
    public let resolvedDisplayNameOverride: String?
    public let isOnline: Bool
    public let isSelected: Bool
    public let localIdentity: String
    public let customNote: String?
    public let serverKey: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionKey: String?
    public let onLoadAvatar: ((String, String?) async throws -> Data?)?
    public let onSelect: () -> Void

    public init(
        conversation: MumboDirectConversation,
        resolvedDisplayNameOverride: String? = nil,
        isOnline: Bool = false,
        isSelected: Bool = false,
        localIdentity: String = "",
        customNote: String? = nil,
        serverKey: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionKey: String? = nil,
        onLoadAvatar: ((String, String?) async throws -> Data?)? = nil,
        onSelect: @escaping () -> Void
    ) {
        self.conversation = conversation
        self.resolvedDisplayNameOverride = resolvedDisplayNameOverride
        self.isOnline = isOnline
        self.isSelected = isSelected
        self.localIdentity = localIdentity
        self.customNote = customNote
        self.serverKey = serverKey
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionKey = avatarVersionKey
        self.onLoadAvatar = onLoadAvatar
        self.onSelect = onSelect
    }

    private var previewText: String {
        let base = conversation.lastMessagePreview
        guard !base.isEmpty else { return "" }
        if !localIdentity.isEmpty, conversation.lastMessageSenderIdentity == localIdentity {
            return String(format: String(localized: "You: %@"), base)
        }
        return base
    }

    private var displayTitle: String {
        MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
            peerIdentity: conversation.peerIdentity,
            peerDisplayName: conversation.peerDisplayName,
            knownDisplayName: resolvedDisplayNameOverride
        )
    }

    private var relativeTime: String {
        MumboDirectMessageUIStyle.relativeTimestamp(from: conversation.lastMessageAt)
    }

    private var accessibilitySummary: String {
        var parts = [displayTitle]
        parts.append(isOnline ? String(localized: "Online") : String(localized: "Offline"))
        if !previewText.isEmpty {
            parts.append(previewText)
        }
        if conversation.unreadCount == 1 {
            parts.append(String(localized: "1 unread direct message"))
        } else if conversation.unreadCount > 1 {
            parts.append(String(format: String(localized: "%lld unread direct messages"), Int64(conversation.unreadCount)))
        }
        return parts.joined(separator: ", ")
    }

    public var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                MumboDirectAvatarWithPresenceView(
                    userID: conversation.peerIdentity,
                    displayName: displayTitle,
                    size: MumboDirectMessageUIStyle.rowAvatarSize,
                    isOnline: isOnline,
                    serverKey: serverKey,
                    localIdentity: localIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    versionKey: avatarVersionKey,
                    loadAvatar: onLoadAvatar
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(displayTitle)
                            .font(.subheadline.weight(conversation.unreadCount > 0 ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let customNote, !customNote.isEmpty {
                            Text(customNote)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 4)

                        if !relativeTime.isEmpty {
                            Text(relativeTime)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    HStack(alignment: .center, spacing: 6) {
                        Text(previewText)
                            .font(.caption)
                            .foregroundStyle(conversation.unreadCount > 0 ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        ZStack {
                            if conversation.unreadCount > 0 {
                                MumboDirectMessageBadgeView(count: conversation.unreadCount)
                                    .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                            }
                        }
                        .animation(
                            MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                            value: conversation.unreadCount
                        )
                    }
                }
            }
            .padding(.horizontal, MumboDirectMessageUIStyle.rowHorizontalPadding)
            .padding(.vertical, MumboDirectMessageUIStyle.rowVerticalPadding)
            .background(
                RoundedRectangle(cornerRadius: MumboDirectMessageUIStyle.rowCornerRadius, style: .continuous)
                    .fill(isSelected ? MumboDirectMessageUIStyle.selectedRowFill(for: colorScheme) : Color.clear)
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isSelected
            )
            .contentShape(RoundedRectangle(cornerRadius: MumboDirectMessageUIStyle.rowCornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Searchable `+` New Direct Message picker popover.
public struct MumboNewDirectMessagePickerView: View {
    public let candidates: [MumboDirectMessageCandidate]
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    public let onSelectCandidate: (MumboDirectMessageCandidate) -> Void

    @State private var searchText: String = ""

    public init(
        candidates: [MumboDirectMessageCandidate],
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        onLoadUserAvatar: ((String, String?) async throws -> Data?)? = nil,
        onSelectCandidate: @escaping (MumboDirectMessageCandidate) -> Void
    ) {
        self.candidates = candidates
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.onLoadUserAvatar = onLoadUserAvatar
        self.onSelectCandidate = onSelectCandidate
    }

    private var filteredCandidates: [MumboDirectMessageCandidate] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selfID = localIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.filter { candidate in
            guard candidate.identity != selfID else { return false }
            guard !trimmed.isEmpty else { return true }
            return candidate.displayName.lowercased().contains(trimmed)
                || candidate.identity.lowercased().contains(trimmed)
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "New Direct Message"))
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 12)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search people…"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12)

            Divider()

            let results = filteredCandidates
            if results.isEmpty {
                Text(String(localized: "No matching people"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(results) { candidate in
                            Button {
                                onSelectCandidate(candidate)
                            } label: {
                                HStack(spacing: 10) {
                                    MumboDirectAvatarWithPresenceView(
                                        userID: candidate.identity,
                                        displayName: candidate.displayName,
                                        size: MumboDirectMessageUIStyle.pickerAvatarSize,
                                        isOnline: candidate.isOnline,
                                        serverKey: serverKey,
                                        localIdentity: localIdentity,
                                        sessionScopeGeneration: sessionScopeGeneration,
                                        versionKey: avatarVersionsByID[candidate.identity] ?? candidate.avatarETag,
                                        loadAvatar: onLoadUserAvatar
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(candidate.displayName)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let handle = MumboDirectMessageDisplayLogic.formattedHandle(for: candidate.identity) {
                                            Text("@\(handle)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if candidate.isIgnored {
                                        Text(String(localized: "Ignored"))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.primary.opacity(0.08), in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: MumboDirectMessageUIStyle.pickerRowHeight)
                                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
                .mumboScrollEdgeEffect()
            }
        }
        .frame(width: MumboDirectMessageUIStyle.pickerWidth)
        .frame(maxHeight: MumboDirectMessageUIStyle.pickerMaxHeight)
    }
}

/// Dedicated 1:1 Direct Message header bar with peer identity and one-click
/// `"Back to #<Channel>"` capsule button (preserves active LiveKit voice connection).
public struct MumboDirectMessageHeaderView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let peerIdentity: String
    public let displayName: String
    public let channelName: String
    public let isOnline: Bool
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionKey: String?
    public let onLoadAvatar: ((String, String?) async throws -> Data?)?
    public let onBackToChannel: () -> Void

    public init(
        peerIdentity: String,
        displayName: String,
        channelName: String,
        isOnline: Bool = false,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionKey: String? = nil,
        onLoadAvatar: ((String, String?) async throws -> Data?)? = nil,
        onBackToChannel: @escaping () -> Void
    ) {
        self.peerIdentity = peerIdentity
        self.displayName = displayName
        self.channelName = channelName
        self.isOnline = isOnline
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionKey = avatarVersionKey
        self.onLoadAvatar = onLoadAvatar
        self.onBackToChannel = onBackToChannel
    }

    private var backButtonTitle: String {
        String(format: String(localized: "Back to #%@"), channelName)
    }

    public var body: some View {
        HStack(spacing: 10) {
            MumboDirectAvatarWithPresenceView(
                userID: peerIdentity,
                displayName: displayName,
                size: MumboDirectMessageUIStyle.headerAvatarSize,
                isOnline: isOnline,
                serverKey: serverKey,
                localIdentity: localIdentity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: avatarVersionKey,
                loadAvatar: onLoadAvatar
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if let handle = MumboDirectMessageDisplayLogic.formattedHandle(for: peerIdentity) {
                        Text("@\(handle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(isOnline ? String(localized: "Online") : String(localized: "Offline"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button(action: onBackToChannel) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text(backButtonTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(MumboDirectMessageUIStyle.backButtonForeground(for: colorScheme))
                .padding(.horizontal, MumboDirectMessageUIStyle.backButtonHorizontalPadding)
                .frame(minHeight: MumboDirectMessageUIStyle.backButtonHeight)
                .background(
                    Capsule()
                        .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.accentColor.opacity(colorScheme == .dark ? 0.40 : 0.25), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(backButtonTitle))
            .accessibilityHint(Text(String(localized: "Back to channel")))
        }
        .padding(.horizontal, MumboDirectMessageUIStyle.headerHorizontalPadding)
        .padding(.vertical, MumboDirectMessageUIStyle.headerVerticalPadding)
        .frame(minHeight: MumboDirectMessageUIStyle.headerHeight)
        .background(.regularMaterial)
    }
}

/// Empty state rendered inside a dedicated 1:1 DM thread before any messages exist.
public struct MumboDirectMessageEmptyStateView: View {
    public let peerIdentity: String
    public let displayName: String
    public let isOnline: Bool
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionKey: String?
    public let onLoadAvatar: ((String, String?) async throws -> Data?)?

    public init(
        peerIdentity: String,
        displayName: String,
        isOnline: Bool = false,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionKey: String? = nil,
        onLoadAvatar: ((String, String?) async throws -> Data?)? = nil
    ) {
        self.peerIdentity = peerIdentity
        self.displayName = displayName
        self.isOnline = isOnline
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionKey = avatarVersionKey
        self.onLoadAvatar = onLoadAvatar
    }

    public var body: some View {
        VStack(spacing: 10) {
            MumboDirectAvatarWithPresenceView(
                userID: peerIdentity,
                displayName: displayName,
                size: MumboDirectMessageUIStyle.emptyStateAvatarSize,
                isOnline: isOnline,
                serverKey: serverKey,
                localIdentity: localIdentity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: avatarVersionKey,
                loadAvatar: onLoadAvatar
            )
            Text(String(format: String(localized: "Start a conversation with %@"), displayName))
                .font(.headline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Text(String(format: String(localized: "Messages are private between you and %@."), displayName))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Static inline banner rendered above the DM composer when a guest cannot send direct messages
/// (`guest_direct_messages == false` or after HTTP `403 account_required`).
public struct MumboGuestDirectMessageBannerView: View {
    public let onSignIn: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    public init(onSignIn: (() -> Void)? = nil) {
        self.onSignIn = onSignIn
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(MumboDirectMessageUIStyle.backButtonForeground(for: colorScheme))

            Text(l10n(MumboAccountAuthCopy.directMessagesRequireAccount))
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let onSignIn {
                Button(l10n("Sign In")) {
                    onSignIn()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel(l10n("Sign In"))
            }
        }
        .padding(.horizontal, MumboDirectMessageUIStyle.guestBannerHorizontalPadding)
        .padding(.vertical, MumboDirectMessageUIStyle.guestBannerVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: MumboDirectMessageUIStyle.guestBannerCornerRadius, style: .continuous)
                .fill(MumboDirectMessageUIStyle.guestBannerBackground(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MumboDirectMessageUIStyle.guestBannerCornerRadius, style: .continuous)
                .strokeBorder(MumboDirectMessageUIStyle.guestBannerBorder(for: colorScheme), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }
}
