import MumboCore
import SwiftUI

/// Design tokens for `@user` and `@all` autocomplete popover, inline mention pills,
/// self/`@all` bubble highlights, and sidebar `@` unread mention badges.
/// Recorded as the Apple-First benchmark under `docs/ui-reference/mentions-and-direct-messages/`.
public enum MumboMentionUIStyle {
    public static let popoverCornerRadius: CGFloat = 14
    public static let popoverRowHeight: CGFloat = 40
    public static let popoverMaxVisibleRows: Int = 6
    public static let popoverHorizontalPadding: CGFloat = 8
    public static let popoverVerticalPadding: CGFloat = 6
    public static let popoverRowHorizontalPadding: CGFloat = 10
    public static let popoverRowCornerRadius: CGFloat = 9
    public static let popoverAvatarSize: CGFloat = 24
    public static let popoverBottomSpacing: CGFloat = 6
    public static let popoverMaxHeight: CGFloat =
        CGFloat(popoverMaxVisibleRows) * popoverRowHeight + popoverVerticalPadding * 2
    public static let pillCornerRadius: CGFloat = 6
    public static let pillHorizontalPadding: CGFloat = 4
    public static let pillVerticalPadding: CGFloat = 1
    public static let highlightAccentBarWidth: CGFloat = 3
    public static let highlightAccentBarVerticalInset: CGFloat = 7
    public static let sidebarBadgeMinWidth: CGFloat = 18
    public static let sidebarBadgeHeight: CGFloat = 18
    public static let sidebarBadgeFontSize: CGFloat = 10

    /// Localized `@all` token label without leading `@` (`"all"` in `en`, `"所有人"` in `zh-Hans`).
    public static var localizedAllTokenLabel: String {
        let raw = String(localized: "@all").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.hasPrefix("@") ? String(raw.dropFirst()) : raw
    }
}

/// High-contrast WCAG AA (`>= 4.5:1`) Light/Dark palette for mention highlights, pills, and badges.
public enum MumboMentionPalette {
    /// Amber-700 `#B45309` — contrast vs `#FFFFFF` is `5.02:1` (passes WCAG AA in Light & Dark).
    public static let badgeFill = Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0)
    /// Amber-800 `#92400E` — crisp dark amber text for Light-mode pill/accent foregrounds (`> 6:1`).
    public static let accentTextLight = Color(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0)
    /// Amber-300 `#FCD34D` — crisp luminous amber text for Dark-mode pill/accent foregrounds (`> 8:1`).
    public static let accentTextDark = Color(red: 252.0 / 255.0, green: 211.0 / 255.0, blue: 77.0 / 255.0)
    /// Warm amber accent bar for self/`@all` mentioned incoming bubbles.
    public static func highlightAccentBar(for colorScheme: ColorScheme) -> Color {
        colorScheme == .light
            ? Color(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0)
            : Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
    }

    public static func highlightWash(for colorScheme: ColorScheme) -> Color {
        colorScheme == .light
            ? Color(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0).opacity(0.11)
            : Color(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0).opacity(0.16)
    }

    public static func highlightBorder(for colorScheme: ColorScheme) -> Color {
        colorScheme == .light
            ? Color(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0).opacity(0.42)
            : Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0).opacity(0.46)
    }

    public static func selfPillForeground(for colorScheme: ColorScheme, isOutgoing: Bool) -> Color {
        if isOutgoing { return .white }
        return colorScheme == .light ? accentTextLight : accentTextDark
    }

    public static func selfPillBackground(for colorScheme: ColorScheme, isOutgoing: Bool) -> Color {
        if isOutgoing { return Color.black.opacity(0.26) }
        return colorScheme == .light
            ? Color(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0).opacity(0.22)
            : Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0).opacity(0.24)
    }

    public static func userPillForeground(for colorScheme: ColorScheme, isOutgoing: Bool) -> Color {
        if isOutgoing { return .white }
        return colorScheme == .light
            ? Color(red: 29.0 / 255.0, green: 78.0 / 255.0, blue: 216.0 / 255.0) // Blue-700, >6:1
            : Color(red: 147.0 / 255.0, green: 197.0 / 255.0, blue: 253.0 / 255.0) // Blue-300, >8:1
    }

    public static func userPillBackground(for colorScheme: ColorScheme, isOutgoing: Bool) -> Color {
        if isOutgoing { return Color.black.opacity(0.22) }
        return colorScheme == .light
            ? Color(red: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0).opacity(0.13)
            : Color(red: 96.0 / 255.0, green: 165.0 / 255.0, blue: 250.0 / 255.0).opacity(0.20)
    }
}

/// Pure resolver deciding whether a message bubble receives a self-mention or `@all` highlight.
public enum MumboMentionBubbleHighlight: Equatable, Sendable {
    case none
    case selfMention
    case mentionAll

    public static func resolve(
        for message: MumboChatMessage,
        localIdentity: String?,
        isMine: Bool,
        isDirectMessage: Bool,
        isFailed: Bool
    ) -> MumboMentionBubbleHighlight {
        guard !isMine, !isDirectMessage, !isFailed else { return .none }
        let localLower = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let localLower, !localLower.isEmpty,
           message.mentionIdentities.contains(where: {
               $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == localLower
           }) {
            return .selfMention
        }
        if message.mentionAll {
            return .mentionAll
        }
        return .none
    }

    public var isHighlighted: Bool {
        self != .none
    }
}

/// Pure state helper for keyboard navigation inside the `@` autocomplete popover.
public enum MumboMentionNavigation {
    public static func moveIndex(
        current: Int,
        delta: Int,
        count: Int
    ) -> Int {
        guard count > 0 else { return 0 }
        let wrapped = (current + delta) % count
        return wrapped < 0 ? wrapped + count : wrapped
    }

    public static func clampedIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(index, count - 1))
    }
}

/// Compact `@` mention unread badge capsule displayed beside the numeric unread count
/// on channel rows when `unreadMentionCountsByChannel[channelID] > 0`.
public struct MumboMentionBadgeView: View {
    public let count: Int

    public init(count: Int) {
        self.count = count
    }

    public var body: some View {
        if count > 0 {
            Text("@")
                .font(.system(size: MumboMentionUIStyle.sidebarBadgeFontSize, weight: .bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 5)
                .frame(
                    minWidth: MumboMentionUIStyle.sidebarBadgeMinWidth,
                    minHeight: MumboMentionUIStyle.sidebarBadgeHeight
                )
                .background(MumboMentionPalette.badgeFill, in: Capsule())
                .accessibilityLabel(
                    Text(
                        count == 1
                            ? String(localized: "1 unread mention")
                            : String(localized: "\(count) unread mentions")
                    )
                )
        }
    }
}

/// Clean rounded leading accent bar for self/`@all` mentioned incoming bubbles.
/// Shifts inward by `IMessageBubbleMetrics.tailWidth` when the curved tail occupies
/// the leading edge so the bar hugs the bubble body instead of clipping into the tail.
public struct MumboMentionAccentBarOverlay: View {
    public let side: IMessageBubbleSide
    public let showsTail: Bool
    public let layoutDirection: LayoutDirection

    @Environment(\.colorScheme) private var colorScheme

    public init(
        side: IMessageBubbleSide,
        showsTail: Bool,
        layoutDirection: LayoutDirection = .leftToRight
    ) {
        self.side = side
        self.showsTail = showsTail
        self.layoutDirection = layoutDirection
    }

    private var leadingInset: CGFloat {
        guard showsTail else { return 2.5 }
        return side == .leading ? IMessageBubbleMetrics.tailWidth + 2.5 : 2.5
    }

    public var body: some View {
        Capsule()
            .fill(MumboMentionPalette.highlightAccentBar(for: colorScheme))
            .frame(width: MumboMentionUIStyle.highlightAccentBarWidth)
            .padding(.vertical, MumboMentionUIStyle.highlightAccentBarVerticalInset)
            .padding(.leading, leadingInset)
            .allowsHitTesting(false)
    }
}

/// Floating Apple Liquid Glass `@` mention autocomplete popover anchored directly above
/// the message composer without shifting the `#525` `+` menu or inline Send button.
public struct MumboMentionAutocompletePopover: View {
    public let candidates: [MumboMentionCandidate]
    public let selectedIndex: Int
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let loadAvatar: ((String, String?) async throws -> Data?)?
    public let onSelect: (MumboMentionCandidate) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        candidates: [MumboMentionCandidate],
        selectedIndex: Int,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        loadAvatar: ((String, String?) async throws -> Data?)? = nil,
        onSelect: @escaping (MumboMentionCandidate) -> Void
    ) {
        self.candidates = candidates
        self.selectedIndex = selectedIndex
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.loadAvatar = loadAvatar
        self.onSelect = onSelect
    }

    private var safeSelectedIndex: Int {
        MumboMentionNavigation.clampedIndex(selectedIndex, count: candidates.count)
    }

    private var preferredHeight: CGFloat {
        let rows = min(candidates.count, MumboMentionUIStyle.popoverMaxVisibleRows)
        return CGFloat(rows) * MumboMentionUIStyle.popoverRowHeight
            + MumboMentionUIStyle.popoverVerticalPadding * 2
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                        candidateRow(candidate, isSelected: index == safeSelectedIndex)
                            .id(candidate.id)
                    }
                }
                .padding(.horizontal, MumboMentionUIStyle.popoverHorizontalPadding)
                .padding(.vertical, MumboMentionUIStyle.popoverVerticalPadding)
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: candidates.count > MumboMentionUIStyle.popoverMaxVisibleRows)
            .frame(height: min(preferredHeight, MumboMentionUIStyle.popoverMaxHeight))
            .onChange(of: selectedIndex) { _, newValue in
                let clamped = MumboMentionNavigation.clampedIndex(newValue, count: candidates.count)
                guard candidates.indices.contains(clamped) else { return }
                withAnimation(MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(candidates[clamped].id, anchor: .center)
                }
            }
        }
        .modifier(MentionPopoverGlassModifier())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(localized: "Mention suggestions")))
    }

    private func candidateRow(_ candidate: MumboMentionCandidate, isSelected: Bool) -> some View {
        let primaryText: Color = colorScheme == .dark ? Color.white : Color(red: 0.09, green: 0.09, blue: 0.11)
        let secondaryText: Color = colorScheme == .dark
            ? Color(red: 0.74, green: 0.75, blue: 0.78)
            : Color(red: 0.36, green: 0.37, blue: 0.41)
        let presenceGreen = Color(red: 0.13, green: 0.77, blue: 0.37)

        return Button {
            onSelect(candidate)
        } label: {
            HStack(spacing: 10) {
                if candidate.isAll {
                    ZStack {
                        Circle()
                            .fill(MumboMentionPalette.badgeFill)
                            .frame(
                                width: MumboMentionUIStyle.popoverAvatarSize,
                                height: MumboMentionUIStyle.popoverAvatarSize
                            )
                        Text("@")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("@\(candidate.displayName)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                        Text(String(localized: "Notify everyone in channel"))
                            .font(.caption2)
                            .foregroundStyle(secondaryText)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Text("@all")
                        .font(.caption.monospaced())
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                } else {
                    MumboAvatarView(
                        userID: candidate.identity,
                        displayName: candidate.displayName,
                        size: MumboMentionUIStyle.popoverAvatarSize,
                        serverKey: serverKey,
                        identity: localIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        versionKey: avatarVersionsByID[candidate.identity] ?? candidate.avatarETag,
                        usesInitialFallback: true,
                        loadAvatar: candidate.hasAvatar ? loadAvatar : nil
                    )
                    .accessibilityHidden(true)

                    Text(candidate.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text("@\(candidate.identity)")
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if candidate.isInActiveChannel {
                        Circle()
                            .fill(presenceGreen)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.horizontal, MumboMentionUIStyle.popoverRowHorizontalPadding)
            .frame(maxWidth: .infinity, minHeight: MumboMentionUIStyle.popoverRowHeight - 2, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MumboMentionUIStyle.popoverRowCornerRadius, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(colorScheme == .light ? 0.14 : 0.28)
                            : Color.clear
                    )
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isSelected
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            candidate.isAll
                ? Text(String(localized: "Mention everyone (@all)"))
                : Text("\(candidate.displayName), @\(candidate.identity)")
        )
        .accessibilityHint(
            candidate.isInActiveChannel && !candidate.isAll
                ? Text(String(localized: "In channel"))
                : Text("")
        )
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

private struct MentionPopoverGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MumboMentionUIStyle.popoverCornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        colorScheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.14),
                        lineWidth: 0.75
                    )
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .light ? 0.14 : 0.36),
                    radius: 14,
                    y: 4
                )
        } else {
            fallbackBody(content, shape: shape)
        }
        #else
        fallbackBody(content, shape: shape)
        #endif
    }

    private func fallbackBody(_ content: Content, shape: RoundedRectangle) -> some View {
        content
            .background(.regularMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.14),
                    lineWidth: 0.75
                )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .light ? 0.14 : 0.36),
                radius: 14,
                y: 4
            )
    }
}
