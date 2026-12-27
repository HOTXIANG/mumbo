import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Shared action descriptor for a message bubble's unified context menu.
///
/// Consumed by both macOS `NSMenu` (inside `MumboSelectableMessageTextView`) and
/// SwiftUI `.contextMenu` (bubble padding, containers, bubbleless 1–3 emoji messages,
/// and iOS/iPadOS long-press / secondary-click).
public struct MumboMessageBubbleMenuDescriptor {
    public let messageID: UUID
    public let isSystemEvent: Bool
    public let isDeleted: Bool
    public let fullBody: String
    public let showsMessageActions: Bool
    public let onCopy: (String) -> Void
    public let onToggleReaction: ((String) -> Void)?
    public let onMoreEmoji: (() -> Void)?
    public let onReply: (() -> Void)?
    public let onEdit: (() -> Void)?
    public let onDelete: (() -> Void)?
    public let onShowReadBy: (() -> Void)?

    public init(
        messageID: UUID,
        isSystemEvent: Bool,
        isDeleted: Bool,
        fullBody: String,
        showsMessageActions: Bool,
        onCopy: @escaping (String) -> Void,
        onToggleReaction: ((String) -> Void)? = nil,
        onMoreEmoji: (() -> Void)? = nil,
        onReply: (() -> Void)? = nil,
        onEdit: (() -> Void)? = nil,
        onDelete: (() -> Void)? = nil,
        onShowReadBy: (() -> Void)? = nil
    ) {
        self.messageID = messageID
        self.isSystemEvent = isSystemEvent
        self.isDeleted = isDeleted
        self.fullBody = fullBody
        self.showsMessageActions = showsMessageActions
        self.onCopy = onCopy
        self.onToggleReaction = onToggleReaction
        self.onMoreEmoji = onMoreEmoji
        self.onReply = onReply
        self.onEdit = onEdit
        self.onDelete = onDelete
        self.onShowReadBy = onShowReadBy
    }

    public func resolveCopyAction(selectedText: String?) -> MumboMessageCopyAction {
        MumboMessageCopyAction.resolve(
            isSystemEvent: isSystemEvent,
            isDeleted: isDeleted,
            fullBody: fullBody,
            selectedText: selectedText
        )
    }
}

enum MumboBubbleContextMenuLabels {
    static func localized(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }
}

#if os(macOS)
/// Per-row invalidation token updated only when a bubble's text selection flips
/// between empty and non-empty so scrolling and drag-selection never invalidate the timeline.
@MainActor
final class MumboMessageSelectionObserver: ObservableObject {
    @Published private(set) var revision: UInt = 0

    func notifySelectionPresenceChanged() {
        revision &+= 1
    }
}

/// Lightweight weak-reference registry mapping message IDs to their mounted macOS
/// selectable text view so right-clicking bubble padding or container space honors
/// an active selection inside that same bubble.
@MainActor
final class MumboMessageSelectionRegistry {
    static let shared = MumboMessageSelectionRegistry()

    private struct WeakTextView {
        weak var value: MumboMessageNSTextView?
    }

    private struct WeakObserver {
        weak var value: MumboMessageSelectionObserver?
    }

    private var textViews: [UUID: WeakTextView] = [:]
    private var observers: [UUID: WeakObserver] = [:]
    private var lastHasSelection: [UUID: Bool] = [:]

    func register(textView: MumboMessageNSTextView, for messageID: UUID) {
        let changedInstance = textViews[messageID]?.value !== textView
        textViews[messageID] = WeakTextView(value: textView)
        let hasSelection = textView.selectedRange().length > 0
        let previous = lastHasSelection[messageID]
        lastHasSelection[messageID] = hasSelection
        // Avoid publishing synchronously from makeNSView / updateNSView.
        if changedInstance, let previous, previous != hasSelection, let observer = observers[messageID]?.value {
            Task { @MainActor [weak observer] in
                observer?.notifySelectionPresenceChanged()
            }
        }
    }

    func unregister(textView: MumboMessageNSTextView, for messageID: UUID) {
        guard let current = textViews[messageID]?.value, current === textView else {
            if textViews[messageID]?.value == nil {
                textViews.removeValue(forKey: messageID)
                lastHasSelection.removeValue(forKey: messageID)
            }
            return
        }
        textViews.removeValue(forKey: messageID)
        let hadSelection = lastHasSelection.removeValue(forKey: messageID) ?? false
        // Avoid publishing synchronously from dismantleNSView.
        if hadSelection, let observer = observers[messageID]?.value {
            Task { @MainActor [weak observer] in
                observer?.notifySelectionPresenceChanged()
            }
        }
    }

    func registerObserver(_ observer: MumboMessageSelectionObserver, for messageID: UUID) {
        observers[messageID] = WeakObserver(value: observer)
    }

    func unregisterObserver(_ observer: MumboMessageSelectionObserver, for messageID: UUID) {
        if observers[messageID]?.value === observer || observers[messageID]?.value == nil {
            observers.removeValue(forKey: messageID)
        }
    }

    func selectedText(for messageID: UUID) -> String? {
        guard let textView = textViews[messageID]?.value else {
            textViews.removeValue(forKey: messageID)
            return nil
        }
        return textView.currentSelectedText()
    }

    func textViewDidChangeSelection(_ textView: MumboMessageNSTextView, for messageID: UUID?) {
        guard let messageID, textViews[messageID]?.value === textView else { return }
        updateSelectionPresence(for: messageID, hasSelection: textView.selectedRange().length > 0)
    }

    func textViewDidBecomeFirstResponder(_ active: MumboMessageNSTextView) {
        guard let activeWindow = active.window else { return }
        var staleIDs: [UUID] = []
        for (id, box) in textViews {
            guard let other = box.value else {
                staleIDs.append(id)
                continue
            }
            guard other !== active,
                  other.window === activeWindow,
                  other.selectedRange().length > 0 else {
                continue
            }
            other.setSelectedRange(NSRange(location: 0, length: 0))
            updateSelectionPresence(for: id, hasSelection: false)
        }
        for id in staleIDs {
            textViews.removeValue(forKey: id)
            lastHasSelection.removeValue(forKey: id)
        }
    }

    private func updateSelectionPresence(for messageID: UUID, hasSelection: Bool) {
        let previous = lastHasSelection[messageID] ?? false
        guard previous != hasSelection else { return }
        lastHasSelection[messageID] = hasSelection
        if let observer = observers[messageID]?.value {
            observer.notifySelectionPresenceChanged()
        } else {
            observers.removeValue(forKey: messageID)
        }
    }
}

/// Retains menu action closures for the lifetime of an `NSMenu` popup.
final class MumboBubbleMenuActionSink: NSObject {
    private var actions: [() -> Void] = []

    func reset() {
        actions.removeAll(keepingCapacity: true)
    }

    func register(_ action: @escaping () -> Void) -> Int {
        let tag = actions.count
        actions.append(action)
        return tag
    }

    @objc func performMenuAction(_ sender: NSMenuItem) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }
}

/// Builds the canonical unified AppKit `NSMenu` for a message bubble.
enum MumboBubbleContextMenuBuilder {
    static func buildNSMenu(
        from descriptor: MumboMessageBubbleMenuDescriptor,
        selectedText: String?,
        actionSink: MumboBubbleMenuActionSink
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        actionSink.reset()

        func makeItem(
            title: String,
            systemImage: String?,
            isDestructive: Bool = false,
            action: @escaping () -> Void
        ) -> NSMenuItem {
            let item = NSMenuItem(
                title: title,
                action: #selector(MumboBubbleMenuActionSink.performMenuAction(_:)),
                keyEquivalent: ""
            )
            item.target = actionSink
            item.tag = actionSink.register(action)
            item.isEnabled = true
            if isDestructive {
                item.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
            }
            if let systemImage, let image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
                if isDestructive {
                    let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
                    item.image = image.withSymbolConfiguration(config) ?? image
                } else {
                    item.image = image
                }
            }
            return item
        }

        let copyAction = descriptor.resolveCopyAction(selectedText: selectedText)
        if let key = copyAction.localizationKey, let payload = copyAction.payload {
            menu.addItem(makeItem(
                title: MumboBubbleContextMenuLabels.localized(key),
                systemImage: "doc.on.doc",
                action: {
                    descriptor.onCopy(payload)
                }
            ))
        }

        if descriptor.showsMessageActions {
            if let onToggleReaction = descriptor.onToggleReaction {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for emoji in MumboReactionPolicy.quickEmojis {
                    let emojiItem = NSMenuItem(
                        title: emoji,
                        action: #selector(MumboBubbleMenuActionSink.performMenuAction(_:)),
                        keyEquivalent: ""
                    )
                    emojiItem.target = actionSink
                    emojiItem.tag = actionSink.register {
                        onToggleReaction(emoji)
                    }
                    emojiItem.isEnabled = true
                    submenu.addItem(emojiItem)
                }
                if let onMoreEmoji = descriptor.onMoreEmoji {
                    submenu.addItem(.separator())
                    submenu.addItem(makeItem(
                        title: MumboBubbleContextMenuLabels.localized("More Emoji…"),
                        systemImage: "plus.circle",
                        action: {
                            DispatchQueue.main.async {
                                onMoreEmoji()
                            }
                        }
                    ))
                }
                let reactionParent = NSMenuItem(
                    title: MumboBubbleContextMenuLabels.localized("Add Reaction"),
                    action: nil,
                    keyEquivalent: ""
                )
                reactionParent.isEnabled = true
                reactionParent.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil)
                reactionParent.submenu = submenu
                menu.addItem(reactionParent)
            }

            if let onReply = descriptor.onReply {
                menu.addItem(makeItem(
                    title: MumboBubbleContextMenuLabels.localized("Reply"),
                    systemImage: "arrowshape.turn.up.left",
                    action: {
                        DispatchQueue.main.async {
                            onReply()
                        }
                    }
                ))
            }

            if let onEdit = descriptor.onEdit {
                menu.addItem(makeItem(
                    title: MumboBubbleContextMenuLabels.localized("Edit"),
                    systemImage: "pencil",
                    action: {
                        DispatchQueue.main.async {
                            onEdit()
                        }
                    }
                ))
            }

            if let onDelete = descriptor.onDelete {
                menu.addItem(makeItem(
                    title: MumboBubbleContextMenuLabels.localized("Delete"),
                    systemImage: "trash",
                    isDestructive: true,
                    action: {
                        DispatchQueue.main.async {
                            onDelete()
                        }
                    }
                ))
            }

            if let onShowReadBy = descriptor.onShowReadBy {
                if !menu.items.isEmpty {
                    menu.addItem(.separator())
                }
                menu.addItem(makeItem(
                    title: MumboBubbleContextMenuLabels.localized("Read by…"),
                    systemImage: "eye",
                    action: {
                        DispatchQueue.main.async {
                            onShowReadBy()
                        }
                    }
                ))
            }
        }

        return menu
    }
}

/// Custom scroll-safe AppKit `NSTextView` preserving link hover cursors and native
/// left-drag / double-click / triple-click / `Cmd+C` selection while unifying right-click
/// and Ctrl-click into the single bubble context menu without auto-selecting words.
final class MumboMessageNSTextView: NSTextView {
    var bubbleMenuProvider: () -> MumboMessageBubbleMenuDescriptor? = { nil }
    weak var selectionRegistry: MumboMessageSelectionRegistry?

    private let menuActionSink = MumboBubbleMenuActionSink()

    func currentSelectedText() -> String? {
        guard let storage = textStorage else { return nil }
        return MumboMessageCopyAction.selectedSubstring(
            in: storage.string,
            utf16Range: selectedRange()
        )
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            selectionRegistry?.textViewDidBecomeFirstResponder(self)
        }
        return became
    }

    override func mouseDown(with event: NSEvent) {
        let relevantFlags = event.modifierFlags.intersection([.control, .command, .option])
        if relevantFlags == .control, bubbleMenuProvider() != nil {
            guard let menu = self.menu(for: event) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard bubbleMenuProvider() != nil else {
            super.rightMouseDown(with: event)
            return
        }
        // Intentionally skip super.rightMouseDown(with:) so AppKit never auto-selects
        // the word under the cursor or replaces the bubble menu with Look Up / Services.
        guard let menu = self.menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let descriptor = bubbleMenuProvider() else {
            return super.menu(for: event)
        }
        let menu = MumboBubbleContextMenuBuilder.buildNSMenu(
            from: descriptor,
            selectedText: currentSelectedText(),
            actionSink: menuActionSink
        )
        return menu.items.isEmpty ? nil : menu
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let textStorage, let layoutManager, let textContainer else { return }
        let origin = textContainerOrigin
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(.link, in: fullRange) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainer
            ) { rect, _ in
                self.addCursorRect(rect.offsetBy(dx: origin.x, dy: origin.y), cursor: .pointingHand)
            }
        }
    }
}

/// Lightweight, scroll-safe `NSTextView` wrapper (zero blur/shaders) providing
/// restricted Markdown formatting, auto-links, `mumbo-mention://` click handling,
/// pointing-hand link hover cursors, cached intrinsic sizing, native text selection,
/// and the unified bubble right-click menu.
struct MumboSelectableMessageTextView: NSViewRepresentable {
    let text: String
    let isMarkdown: Bool
    let isOutgoing: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let maxWidth: CGFloat?
    let mentionIdentities: [String]
    let mentionAll: Bool
    let localIdentity: String?
    let mentionDisplayNames: [String: String]
    let isDirectMessage: Bool
    let onTapMention: ((String) -> Void)?
    let messageID: UUID?
    let bubbleMenu: MumboMessageBubbleMenuDescriptor?
    var selectionRegistry: MumboMessageSelectionRegistry = .shared

    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MumboMessageNSTextView {
        let textView = MumboMessageNSTextView(frame: .zero)
        let coordinator = context.coordinator
        textView.delegate = coordinator
        coordinator.onTapMention = onTapMention
        coordinator.bubbleMenu = bubbleMenu
        coordinator.messageID = messageID ?? bubbleMenu?.messageID
        coordinator.selectionRegistry = selectionRegistry
        textView.selectionRegistry = selectionRegistry
        textView.bubbleMenuProvider = { [weak coordinator] in
            coordinator?.bubbleMenu
        }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: horizontalPadding, height: verticalPadding)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.usesFindBar = false
        if let container = textView.textContainer {
            container.lineFragmentPadding = 0
            container.widthTracksTextView = true
            container.heightTracksTextView = false
        }
        if let resolvedID = coordinator.messageID {
            selectionRegistry.register(textView: textView, for: resolvedID)
        }
        applyContent(to: textView, coordinator: coordinator)
        return textView
    }

    func updateNSView(_ nsView: MumboMessageNSTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onTapMention = onTapMention
        coordinator.bubbleMenu = bubbleMenu
        coordinator.selectionRegistry = selectionRegistry
        nsView.selectionRegistry = selectionRegistry

        let resolvedID = messageID ?? bubbleMenu?.messageID
        if coordinator.messageID != resolvedID {
            if let oldID = coordinator.messageID {
                selectionRegistry.unregister(textView: nsView, for: oldID)
            }
            if nsView.selectedRange().length > 0 {
                nsView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            coordinator.messageID = resolvedID
        }
        if let resolvedID {
            selectionRegistry.register(textView: nsView, for: resolvedID)
        }

        let targetInset = NSSize(width: horizontalPadding, height: verticalPadding)
        if nsView.textContainerInset != targetInset {
            nsView.textContainerInset = targetInset
            nsView.window?.invalidateCursorRects(for: nsView)
        }
        applyContent(to: nsView, coordinator: coordinator)
    }

    static func dismantleNSView(_ nsView: MumboMessageNSTextView, coordinator: Coordinator) {
        if let oldID = coordinator.messageID {
            coordinator.selectionRegistry?.unregister(textView: nsView, for: oldID)
        }
        coordinator.messageID = nil
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: MumboMessageNSTextView,
        context: Context
    ) -> CGSize? {
        let key = cacheKey
        let padW = horizontalPadding * 2
        let padH = verticalPadding * 2
        let isMinProbe = (proposal.width == 0)
        let capWidth: CGFloat
        if isMinProbe {
            capWidth = (maxWidth.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }) ?? 240
        } else {
            let proposedWidth = proposal.width.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            let validMaxWidth = maxWidth.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            if let validMaxWidth {
                capWidth = proposedWidth.map { min($0, validMaxWidth) } ?? validMaxWidth
            } else {
                capWidth = proposedWidth ?? 520
            }
        }
        return context.coordinator.measureSize(
            key: key,
            isMinProbe: isMinProbe,
            capWidth: capWidth,
            padW: padW,
            padH: padH,
            builder: { buildNSAttributedString() }
        )
    }

    private var cacheKey: ContentKey {
        ContentKey(
            text: text,
            isMarkdown: isMarkdown,
            isOutgoing: isOutgoing,
            colorScheme: colorScheme,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            localIdentity: localIdentity,
            mentionDisplayNames: mentionDisplayNames,
            isDirectMessage: isDirectMessage
        )
    }

    struct ContentKey: Equatable {
        let text: String
        let isMarkdown: Bool
        let isOutgoing: Bool
        let colorScheme: ColorScheme
        let mentionIdentities: [String]
        let mentionAll: Bool
        let localIdentity: String?
        let mentionDisplayNames: [String: String]
        let isDirectMessage: Bool
    }

    private func applyContent(to textView: MumboMessageNSTextView, coordinator: Coordinator) {
        let key = cacheKey
        guard key != coordinator.cachedKey else { return }
        textView.linkTextAttributes = [
            .cursor: NSCursor.pointingHand
        ]
        let built = coordinator.ensureAttributedString(key: key, builder: { buildNSAttributedString() })
        if let storage = textView.textStorage {
            storage.setAttributedString(built)
        }
        textView.window?.invalidateCursorRects(for: textView)
    }

    private func buildNSAttributedString() -> NSAttributedString {
        let baseFont = NSFont.preferredFont(forTextStyle: .body)
        let baseColor: NSColor = isOutgoing ? .white : .labelColor
        let hasMentions = !mentionIdentities.isEmpty || (mentionAll && !isDirectMessage)
        let result = NSMutableAttributedString()

        func appendRuns(_ runs: [MumboRestrictedMarkdown.InlineRun], font: NSFont, color: NSColor) {
            for run in runs {
                switch run {
                case let .text(value):
                    guard hasMentions else {
                        result.append(NSAttributedString(string: value, attributes: [
                            .font: font,
                            .foregroundColor: color
                        ]))
                        continue
                    }
                    let segments = MumboMentionParser.segments(
                        for: value,
                        mentionIdentities: mentionIdentities,
                        mentionAll: mentionAll,
                        localIdentity: localIdentity,
                        candidateNamesByID: mentionDisplayNames,
                        isDirectMessage: isDirectMessage,
                        allDisplayLabel: MumboMentionUIStyle.localizedAllTokenLabel
                    )
                    let pillFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
                    for segment in segments {
                        switch segment {
                        case let .text(plain):
                            result.append(NSAttributedString(string: plain, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                        case let .mentionAll(label):
                            result.append(NSAttributedString(string: " \(label) ", attributes: [
                                .font: pillFont,
                                .foregroundColor: NSColor(MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)),
                                .backgroundColor: NSColor(MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing))
                            ]))
                        case let .mentionUser(identity, label, isSelf):
                            let fg = isSelf
                                ? MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                                : MumboMentionPalette.userPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                            let bg = isSelf
                                ? MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                                : MumboMentionPalette.userPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                            var attrs: [NSAttributedString.Key: Any] = [
                                .font: pillFont,
                                .foregroundColor: NSColor(fg),
                                .backgroundColor: NSColor(bg)
                            ]
                            if let encodedID = identity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                               let url = URL(string: "\(RestrictedMessageBodyView.mentionLinkScheme)://user/\(encodedID)") {
                                attrs[.link] = url
                                attrs[.cursor] = NSCursor.pointingHand
                            }
                            result.append(NSAttributedString(string: " \(label) ", attributes: attrs))
                        }
                    }
                case let .bold(value):
                    let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: boldFont,
                        .foregroundColor: color
                    ]))
                case let .italic(value):
                    let italicFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: italicFont,
                        .foregroundColor: color
                    ]))
                case let .code(value):
                    let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, font.pointSize - 0.5), weight: .regular)
                    let bg: NSColor = isOutgoing
                        ? NSColor.white.withAlphaComponent(0.22)
                        : NSColor.labelColor.withAlphaComponent(colorScheme == .light ? 0.08 : 0.14)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: codeFont,
                        .foregroundColor: isOutgoing ? NSColor.white : color,
                        .backgroundColor: bg
                    ]))
                case let .strikethrough(value):
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: font,
                        .foregroundColor: color,
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue
                    ]))
                case let .link(label, url):
                    result.append(NSAttributedString(string: label, attributes: [
                        .font: font,
                        .foregroundColor: isOutgoing ? NSColor.white : NSColor.controlAccentColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .link: url,
                        .cursor: NSCursor.pointingHand
                    ]))
                }
            }
        }

        if isMarkdown {
            let blocks = MumboRestrictedMarkdown.parse(text, detectAutoLinks: true)
            for (idx, block) in blocks.enumerated() {
                if idx > 0 {
                    result.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
                }
                switch block {
                case let .heading(level, runs):
                    let headingFont = level == 1
                        ? NSFont.preferredFont(forTextStyle: .headline)
                        : NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
                    appendRuns(runs, font: headingFont, color: baseColor)
                case let .bullet(runs):
                    result.append(NSAttributedString(string: "• ", attributes: [
                        .font: baseFont,
                        .foregroundColor: isOutgoing ? NSColor.white.withAlphaComponent(0.8) : NSColor.secondaryLabelColor
                    ]))
                    appendRuns(runs, font: baseFont, color: baseColor)
                case let .quote(runs):
                    let calloutFont = NSFont.preferredFont(forTextStyle: .callout)
                    let quoteColor = isOutgoing ? NSColor.white.withAlphaComponent(0.88) : NSColor.secondaryLabelColor
                    result.append(NSAttributedString(string: "│ ", attributes: [
                        .font: calloutFont,
                        .foregroundColor: isOutgoing ? NSColor.white.withAlphaComponent(0.7) : NSColor.controlAccentColor.withAlphaComponent(0.6)
                    ]))
                    appendRuns(runs, font: calloutFont, color: quoteColor)
                case let .paragraph(runs):
                    appendRuns(runs, font: baseFont, color: baseColor)
                }
            }
        } else {
            let runs = MumboRestrictedMarkdown.expandAutoLinks(in: [.text(text)])
            appendRuns(runs, font: baseFont, color: baseColor)
        }

        return result
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        struct MeasureKey: Hashable {
            let isMinProbe: Bool
            let capWidthTenths: Int
            let padWTenths: Int
            let padHTenths: Int
        }

        var onTapMention: ((String) -> Void)?
        var bubbleMenu: MumboMessageBubbleMenuDescriptor?
        var messageID: UUID?
        weak var selectionRegistry: MumboMessageSelectionRegistry?
        var cachedKey: ContentKey?
        private var cachedAttributed: NSAttributedString?
        private var measuredSizes: [MeasureKey: CGSize] = [:]

        func ensureAttributedString(key: ContentKey, builder: () -> NSAttributedString) -> NSAttributedString {
            if key == cachedKey, let cachedAttributed {
                return cachedAttributed
            }
            let built = builder()
            cachedKey = key
            cachedAttributed = built
            measuredSizes.removeAll(keepingCapacity: true)
            return built
        }

        func measureSize(
            key: ContentKey,
            isMinProbe: Bool,
            capWidth: CGFloat,
            padW: CGFloat,
            padH: CGFloat,
            builder: () -> NSAttributedString
        ) -> CGSize {
            let attributed = ensureAttributedString(key: key, builder: builder)
            let mKey = MeasureKey(
                isMinProbe: isMinProbe,
                capWidthTenths: Int((capWidth * 10).rounded()),
                padWTenths: Int((padW * 10).rounded()),
                padHTenths: Int((padH * 10).rounded())
            )
            if let hit = measuredSizes[mKey] {
                return hit
            }
            let innerMaxWidth = max(1, capWidth - padW)
            let rect = attributed.boundingRect(
                with: NSSize(width: innerMaxWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let naturalWidth = ceil(max(1, rect.width + 2) + padW)
            let measured = CGSize(
                width: isMinProbe ? min(naturalWidth, padW + 1) : min(capWidth, naturalWidth),
                height: ceil(max(1, rect.height) + padH)
            )
            if measuredSizes.count > 12 {
                measuredSizes.removeAll(keepingCapacity: true)
            }
            measuredSizes[mKey] = measured
            return measured
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? MumboMessageNSTextView else { return }
            let targetID = messageID
            Task { @MainActor [weak selectionRegistry, weak textView] in
                guard let textView else { return }
                selectionRegistry?.textViewDidChangeSelection(textView, for: targetID)
            }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let directURL = link as? URL {
                url = directURL
            } else if let str = link as? String {
                url = URL(string: str)
            } else {
                url = nil
            }
            guard let url else { return false }
            if let mentionID = RestrictedMessageBodyView.mentionIdentity(from: url) {
                onTapMention?(mentionID)
                return true
            }
            guard let scheme = url.scheme?.lowercased(),
                  MumboRestrictedMarkdown.allowedLinkSchemes.contains(scheme) else {
                return false
            }
            NSWorkspace.shared.open(url)
            return true
        }
    }
}
#endif

/// Applies the unified bubble `.contextMenu` on bubble padding, containers,
/// bubbleless 1–3 emoji messages, and iOS/iPadOS long-press / secondary-click.
struct MumboUnifiedBubbleContextMenuModifier: ViewModifier {
    let descriptor: MumboMessageBubbleMenuDescriptor
    #if os(macOS)
    @StateObject private var selectionObserver = MumboMessageSelectionObserver()
    #endif

    func body(content: Content) -> some View {
        let base = content
            .contextMenu {
                #if os(macOS)
                let _ = selectionObserver.revision
                let selectedText = MumboMessageSelectionRegistry.shared.selectedText(for: descriptor.messageID)
                #else
                let selectedText: String? = nil
                #endif
                let copyAction = descriptor.resolveCopyAction(selectedText: selectedText)
                if let key = copyAction.localizationKey, let payload = copyAction.payload {
                    Button {
                        #if os(macOS)
                        let liveSelectedText = MumboMessageSelectionRegistry.shared.selectedText(for: descriptor.messageID)
                        let liveAction = descriptor.resolveCopyAction(selectedText: liveSelectedText)
                        if let livePayload = liveAction.payload {
                            descriptor.onCopy(livePayload)
                        }
                        #else
                        descriptor.onCopy(payload)
                        #endif
                    } label: {
                        Label(MumboBubbleContextMenuLabels.localized(key), systemImage: "doc.on.doc")
                    }
                }
                if descriptor.showsMessageActions {
                    if let onToggleReaction = descriptor.onToggleReaction {
                        Menu {
                            ForEach(MumboReactionPolicy.quickEmojis, id: \.self) { emoji in
                                Button(emoji) {
                                    onToggleReaction(emoji)
                                }
                            }
                            if let onMoreEmoji = descriptor.onMoreEmoji {
                                Divider()
                                Button {
                                    onMoreEmoji()
                                } label: {
                                    Label(MumboBubbleContextMenuLabels.localized("More Emoji…"), systemImage: "plus.circle")
                                }
                            }
                        } label: {
                            Label(MumboBubbleContextMenuLabels.localized("Add Reaction"), systemImage: "face.smiling")
                        }
                    }
                    if let onReply = descriptor.onReply {
                        Button {
                            onReply()
                        } label: {
                            Label(MumboBubbleContextMenuLabels.localized("Reply"), systemImage: "arrowshape.turn.up.left")
                        }
                    }
                    if let onEdit = descriptor.onEdit {
                        Button {
                            onEdit()
                        } label: {
                            Label(MumboBubbleContextMenuLabels.localized("Edit"), systemImage: "pencil")
                        }
                    }
                    if let onDelete = descriptor.onDelete {
                        Button(role: .destructive) {
                            onDelete()
                        } label: {
                            Label(MumboBubbleContextMenuLabels.localized("Delete"), systemImage: "trash")
                        }
                    }
                    if let onShowReadBy = descriptor.onShowReadBy {
                        Divider()
                        Button {
                            onShowReadBy()
                        } label: {
                            Label(MumboBubbleContextMenuLabels.localized("Read by…"), systemImage: "eye")
                        }
                    }
                }
            }

        #if os(macOS)
        base
            .onAppear {
                MumboMessageSelectionRegistry.shared.registerObserver(selectionObserver, for: descriptor.messageID)
            }
            .onChange(of: descriptor.messageID) { oldID, newID in
                MumboMessageSelectionRegistry.shared.unregisterObserver(selectionObserver, for: oldID)
                MumboMessageSelectionRegistry.shared.registerObserver(selectionObserver, for: newID)
            }
            .onDisappear {
                MumboMessageSelectionRegistry.shared.unregisterObserver(selectionObserver, for: descriptor.messageID)
            }
        #else
        base
        #endif
    }
}
