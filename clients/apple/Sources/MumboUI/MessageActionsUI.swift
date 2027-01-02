import MumboCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Design tokens and pure resolution helpers for Apple-first chat message actions:
/// quoted reply, edit banner, `(edited)` indicator, deleted tombstone, and emoji reactions.
///
/// Scroll-performance red line (`docs/UI_DESIGN_RULES.md`):
/// Every row-embedded surface in this file uses flat/tinted scroll-safe fills with hairline
/// borders — **zero** per-item live blur or refraction shaders.
public enum MumboMessageActionsStyle {
    public static let replyBarWidth: CGFloat = 2.5
    public static let replyCornerRadius: CGFloat = 8
    public static let replyHorizontalPadding: CGFloat = 8
    public static let replyVerticalPadding: CGFloat = 5
    public static let replyMaxLines: Int = 1

    public static let reactionPillMinHeight: CGFloat = 24
    public static let reactionPillHorizontalPadding: CGFloat = 7
    public static let reactionPillVerticalPadding: CGFloat = 3
    public static let reactionPillSpacing: CGFloat = 4
    public static let reactionRowTopPadding: CGFloat = 2

    public static let quickEmojiButtonSize: CGFloat = 30
    public static let composerBannerCornerRadius: CGFloat = 12
    public static let composerBannerHorizontalPadding: CGFloat = 12
    public static let composerBannerVerticalPadding: CGFloat = 7
    public static let highlightDurationSeconds: TimeInterval = 1.5

    /// Light/Dark contrast-safe fill for an active (`reactedByMe`) reaction pill.
    public static func activeReactionFill(for colorScheme: ColorScheme) -> Color {
        Color.mumboSelfAccent(for: colorScheme)
            .opacity(colorScheme == .dark ? 0.22 : 0.14)
    }

    /// Light/Dark contrast-safe border for an active (`reactedByMe`) reaction pill.
    public static func activeReactionBorder(for colorScheme: ColorScheme) -> Color {
        Color.mumboSelfAccent(for: colorScheme)
            .opacity(colorScheme == .dark ? 0.58 : 0.52)
    }

    /// Light/Dark scroll-safe fill for an inactive reaction pill.
    public static func inactiveReactionFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055)
    }

    /// Light/Dark hairline border for an inactive reaction pill.
    public static func inactiveReactionBorder(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }

    /// Light/Dark scroll-safe surface for a deleted message tombstone bubble.
    public static func deletedBubbleFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.04)
    }

    /// Light/Dark hairline border for a deleted message tombstone bubble.
    public static func deletedBubbleBorder(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)
    }

    /// Builds a compact 1-line preview string for reply quotes and edit banners.
    public static func previewText(for message: MumboChatMessage) -> String {
        if message.isDeleted {
            return String(localized: "Original message was deleted")
        }
        let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed.replacingOccurrences(of: "\n", with: " ")
        }
        if !message.attachmentIDs.isEmpty {
            return message.attachmentIDs.count == 1
                ? String(localized: "Photo")
                : String(format: String(localized: "%lld photos"), Int64(message.attachmentIDs.count))
        }
        return ""
    }
}

/// Resolution result for a quoted reply's `replyToID` against loaded messages.
public enum MumboQuoteResolution: Equatable, Sendable {
    case found(MumboChatMessage)
    case deleted(MumboChatMessage)
    case unavailable

    public static func resolve(
        replyToID: String?,
        in messages: [MumboChatMessage]
    ) -> MumboQuoteResolution {
        guard let trimmed = replyToID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .unavailable
        }
        guard let match = messages.first(where: { $0.serverMessageID == trimmed }) else {
            return .unavailable
        }
        return match.isDeleted ? .deleted(match) : .found(match)
    }
}

/// Compact wrapping flow layout for reaction pills so multi-reaction rows never clip
/// on narrow iPhone viewports.
public struct MumboReactionFlowLayout: Layout {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public init(
        horizontalSpacing: CGFloat = MumboMessageActionsStyle.reactionPillSpacing,
        verticalSpacing: CGFloat = MumboMessageActionsStyle.reactionPillSpacing
    ) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        var totalHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0
        for (index, row) in rows.enumerated() {
            if index > 0 { totalHeight += verticalSpacing }
            totalHeight += row.height
            maxRowWidth = max(maxRowWidth, row.width)
        }
        return CGSize(width: maxRowWidth, height: totalHeight)
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) * 0.5),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let limit = maxWidth.isFinite ? max(1, maxWidth) : .infinity

        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty && needed > limit {
                rows.append(current)
                current = Row(items: [RowItem(index: index, size: size)], width: size.width, height: size.height)
            } else {
                current.items.append(RowItem(index: index, size: size))
                current.width = needed
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

/// Compact quoted-reply preview rendered directly above a message bubble.
/// Tapping jumps to the referenced message when loaded, or announces the fallback state.
public struct MumboQuotedReplyHeaderView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let resolution: MumboQuoteResolution
    public let isOutgoing: Bool
    public let onTap: () -> Void

    public init(
        resolution: MumboQuoteResolution,
        isOutgoing: Bool,
        onTap: @escaping () -> Void
    ) {
        self.resolution = resolution
        self.isOutgoing = isOutgoing
        self.onTap = onTap
    }

    private var senderLabel: String? {
        switch resolution {
        case let .found(msg):
            return msg.senderName
        case .deleted, .unavailable:
            return nil
        }
    }

    private var previewLabel: String {
        switch resolution {
        case let .found(msg):
            return MumboMessageActionsStyle.previewText(for: msg)
        case .deleted:
            return String(localized: "Original message was deleted")
        case .unavailable:
            return String(localized: "Original message unavailable")
        }
    }

    private var isInteractive: Bool {
        if case .found = resolution { return true }
        return false
    }

    private var barColor: Color {
        switch resolution {
        case .found:
            return Color.mumboSelfAccent(for: colorScheme)
        case .deleted, .unavailable:
            return Color.secondary.opacity(0.55)
        }
    }

    private var fillColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }

    private var accessibilityText: String {
        if let senderLabel {
            return String(format: String(localized: "Reply to %@: %@"), senderLabel, previewLabel)
        }
        return previewLabel
    }

    public var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: MumboMessageActionsStyle.replyBarWidth / 2, style: .continuous)
                    .fill(barColor)
                    .frame(width: MumboMessageActionsStyle.replyBarWidth)

                VStack(alignment: .leading, spacing: 1) {
                    if let senderLabel {
                        Text(senderLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.mumboSelfAccent(for: colorScheme))
                            .lineLimit(1)
                    }
                    Text(previewLabel)
                        .font(.caption2)
                        .italic(!isInteractive)
                        .foregroundStyle(.secondary)
                        .lineLimit(MumboMessageActionsStyle.replyMaxLines)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, MumboMessageActionsStyle.replyHorizontalPadding)
            .padding(.vertical, MumboMessageActionsStyle.replyVerticalPadding)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                RoundedRectangle(cornerRadius: MumboMessageActionsStyle.replyCornerRadius, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: MumboMessageActionsStyle.replyCornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: MumboMessageActionsStyle.replyCornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityHint(
            Text(
                isInteractive
                    ? String(localized: "Jump to original message")
                    : String(localized: "Original message is not available")
            )
        )
    }
}

/// Scroll-safe deleted message tombstone bubble (zero blur/refraction shaders).
public struct MumboDeletedMessageBubbleView: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "trash")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(String(localized: "This message was deleted"))
                .font(.subheadline)
                .italic()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, MumboChatStyle.bubbleHorizontalPadding)
        .padding(.vertical, MumboChatStyle.bubbleVerticalPadding - 1)
        .background(
            Capsule()
                .fill(MumboMessageActionsStyle.deletedBubbleFill(for: colorScheme))
        )
        .overlay(
            Capsule()
                .strokeBorder(MumboMessageActionsStyle.deletedBubbleBorder(for: colorScheme), lineWidth: 0.75)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "This message was deleted")))
    }
}

/// Subtle localized `(edited)` marker shown on edited non-deleted messages.
public struct MumboEditedIndicatorView: View {
    public init() {}

    public var body: some View {
        Text(String(localized: "(edited)"))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text(String(localized: "Edited")))
    }
}

/// Wrapping row of toggleable emoji reaction pills beneath a message bubble.
/// Uses flat scroll-safe tinted surfaces with hairline borders (zero blur shaders).
public struct MumboReactionPillsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let reactions: [MumboReactionSummary]
    public let alignment: HorizontalAlignment
    public let onToggle: (String) -> Void
    public let onAddReaction: (() -> Void)?

    public init(
        reactions: [MumboReactionSummary],
        alignment: HorizontalAlignment = .leading,
        onToggle: @escaping (String) -> Void,
        onAddReaction: (() -> Void)? = nil
    ) {
        self.reactions = reactions
        self.alignment = alignment
        self.onToggle = onToggle
        self.onAddReaction = onAddReaction
    }

    public var body: some View {
        if !reactions.isEmpty {
            HStack(spacing: 0) {
                if alignment == .trailing {
                    Spacer(minLength: 0)
                }
                MumboReactionFlowLayout {
                    ForEach(reactions, id: \.emoji) { reaction in
                        reactionPill(reaction)
                            .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    }
                    if let onAddReaction {
                        Button(action: onAddReaction) {
                            Image(systemName: "face.smiling")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 26, minHeight: MumboMessageActionsStyle.reactionPillMinHeight)
                                .background(
                                    Capsule()
                                        .fill(MumboMessageActionsStyle.inactiveReactionFill(for: colorScheme))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            MumboMessageActionsStyle.inactiveReactionBorder(for: colorScheme),
                                            lineWidth: 0.75
                                        )
                                )
                        }
                        .buttonStyle(MumboInteractivePressButtonStyle())
                        .accessibilityLabel(Text(String(localized: "Add Reaction")))
                    }
                }
                .animation(
                    MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                    value: reactions.map(\.emoji)
                )
                if alignment == .leading {
                    Spacer(minLength: 0)
                }
            }
            .padding(.top, MumboMessageActionsStyle.reactionRowTopPadding)
        }
    }

    private func reactionPill(_ reaction: MumboReactionSummary) -> some View {
        let isActive = reaction.reactedByMe
        let fill = isActive
            ? MumboMessageActionsStyle.activeReactionFill(for: colorScheme)
            : MumboMessageActionsStyle.inactiveReactionFill(for: colorScheme)
        let border = isActive
            ? MumboMessageActionsStyle.activeReactionBorder(for: colorScheme)
            : MumboMessageActionsStyle.inactiveReactionBorder(for: colorScheme)
        let countColor = isActive ? Color.mumboSelfAccent(for: colorScheme) : Color.secondary
        let label = reaction.reactedByMe
            ? String(format: String(localized: "%@, %lld reactions, reacted by you"), reaction.emoji, Int64(reaction.count))
            : String(format: String(localized: "%@, %lld reactions"), reaction.emoji, Int64(reaction.count))

        return Button {
            onToggle(reaction.emoji)
        } label: {
            HStack(spacing: 4) {
                Text(reaction.emoji)
                    .font(.system(size: 13))
                Text("\(reaction.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(countColor)
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, MumboMessageActionsStyle.reactionPillHorizontalPadding)
            .padding(.vertical, MumboMessageActionsStyle.reactionPillVerticalPadding)
            .frame(minHeight: MumboMessageActionsStyle.reactionPillMinHeight)
            .background(Capsule().fill(fill))
            .overlay(Capsule().strokeBorder(border, lineWidth: isActive ? 1.0 : 0.75))
            .contentShape(Capsule())
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isActive
            )
            .animation(
                MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                value: reaction.count
            )
        }
        .buttonStyle(MumboInteractivePressButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityHint(
            Text(
                isActive
                    ? String(localized: "Tap to remove reaction")
                    : String(localized: "Tap to add reaction")
            )
        )
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// Static composer preview banner shown when replying to or editing a message.
public struct MumboComposerActionBannerView: View {
    public enum Mode: Equatable {
        case reply(senderName: String, preview: String)
        case edit(preview: String)
    }

    @Environment(\.colorScheme) private var colorScheme

    public let mode: Mode
    public let onCancel: () -> Void

    public init(mode: Mode, onCancel: @escaping () -> Void) {
        self.mode = mode
        self.onCancel = onCancel
    }

    private var accentColor: Color {
        switch mode {
        case .reply:
            return Color.mumboSelfAccent(for: colorScheme)
        case .edit:
            return .orange
        }
    }

    private var iconName: String {
        switch mode {
        case .reply:
            return "arrowshape.turn.up.left.fill"
        case .edit:
            return "pencil"
        }
    }

    private var titleText: String {
        switch mode {
        case let .reply(senderName, _):
            return String(format: String(localized: "Replying to %@"), senderName)
        case .edit:
            return String(localized: "Editing message")
        }
    }

    private var previewText: String {
        switch mode {
        case let .reply(_, preview), let .edit(preview):
            return preview
        }
    }

    private var cancelAccessibilityLabel: String {
        switch mode {
        case .reply:
            return String(localized: "Cancel reply")
        case .edit:
            return String(localized: "Cancel edit")
        }
    }

    public var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: MumboMessageActionsStyle.replyBarWidth / 2, style: .continuous)
                .fill(accentColor)
                .frame(width: MumboMessageActionsStyle.replyBarWidth, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Image(systemName: iconName)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accentColor)
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accentColor)
                        .lineLimit(1)
                }
                if !previewText.isEmpty {
                    Text(previewText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(cancelAccessibilityLabel))
        }
        .padding(.horizontal, MumboMessageActionsStyle.composerBannerHorizontalPadding)
        .padding(.vertical, MumboMessageActionsStyle.composerBannerVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: MumboMessageActionsStyle.composerBannerCornerRadius, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MumboMessageActionsStyle.composerBannerCornerRadius, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08),
                    lineWidth: 0.75
                )
        )
    }
}

/// Popover quick emoji reaction picker with curated defaults and a custom/system emoji entry.
public struct MumboQuickReactionPickerView: View {
    public let quickEmojis: [String]
    public let activeEmojis: Set<String>
    public let onSelectEmoji: (String) -> Void
    public let onOpenSystemPicker: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var customEmoji: String = ""
    @FocusState private var isCustomFieldFocused: Bool

    public init(
        quickEmojis: [String] = MumboReactionPolicy.quickEmojis,
        activeEmojis: Set<String> = [],
        onSelectEmoji: @escaping (String) -> Void,
        onOpenSystemPicker: (() -> Void)? = nil
    ) {
        self.quickEmojis = quickEmojis
        self.activeEmojis = activeEmojis
        self.onSelectEmoji = onSelectEmoji
        self.onOpenSystemPicker = onOpenSystemPicker
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(quickEmojis, id: \.self) { emoji in
                    let isSelected = activeEmojis.contains(emoji)
                    Button {
                        onSelectEmoji(emoji)
                    } label: {
                        Text(emoji)
                            .font(.system(size: 18))
                            .frame(
                                width: MumboMessageActionsStyle.quickEmojiButtonSize,
                                height: MumboMessageActionsStyle.quickEmojiButtonSize
                            )
                            .background(
                                Circle()
                                    .fill(isSelected ? Color.accentColor.opacity(0.20) : Color.clear)
                            )
                            .contentShape(Circle())
                            .animation(
                                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                                value: isSelected
                            )
                    }
                    .buttonStyle(MumboInteractivePressButtonStyle())
                    .accessibilityLabel(Text(emoji))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                #if os(macOS)
                Button {
                    isCustomFieldFocused = true
                    if let onOpenSystemPicker {
                        onOpenSystemPicker()
                    } else {
                        NSApp.orderFrontCharacterPalette(nil)
                    }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .frame(
                            width: MumboMessageActionsStyle.quickEmojiButtonSize,
                            height: MumboMessageActionsStyle.quickEmojiButtonSize
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(localized: "More Emoji…")))
                #endif
            }

            HStack(spacing: 6) {
                TextField(String(localized: "Emoji…"), text: $customEmoji)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    .focused($isCustomFieldFocused)
                    .frame(width: 96)
                    .onSubmit {
                        submitCustomEmoji()
                    }
                Button(String(localized: "Add")) {
                    submitCustomEmoji()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(customEmoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
    }

    private func submitCustomEmoji() {
        let trimmed = customEmoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let first = trimmed.first else { return }
        let singleEmoji = String(first)
        customEmoji = ""
        onSelectEmoji(singleEmoji)
    }
}
