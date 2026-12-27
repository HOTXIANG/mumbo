import XCTest
import MumboCore
@testable import MumboUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

final class ComposerQuickEditTests: XCTestCase {
    private func makeMessage(
        senderID: String = "alice",
        serverMessageID: String? = "srv-1",
        body: String = "hello world",
        deliveryState: MumboChatMessage.DeliveryState = .sent,
        kind: MumboChatMessage.Kind = .channel,
        attachmentIDs: [String] = [],
        deletedAt: Date? = nil,
        sentAt: Date = Date()
    ) -> MumboChatMessage {
        MumboChatMessage(
            serverMessageID: serverMessageID,
            senderID: senderID,
            senderName: senderID.capitalized,
            channelID: "ch-general",
            body: body,
            deliveryState: deliveryState,
            kind: kind,
            attachmentIDs: attachmentIDs,
            sentAt: sentAt,
            deletedAt: deletedAt
        )
    }

    // MARK: - Resolver Eligibility

    func testLatestEditableMessageSkipsEmptyAndNilIdentity() {
        let messages = [makeMessage(senderID: "alice", serverMessageID: "srv-1", body: "hi")]
        XCTAssertNil(MumboMessageQuickEditResolver.latestEditableMessage(in: messages, localIdentity: nil))
        XCTAssertNil(MumboMessageQuickEditResolver.latestEditableMessage(in: messages, localIdentity: ""))
        XCTAssertNil(MumboMessageQuickEditResolver.latestEditableMessage(in: messages, localIdentity: "   \n\t "))
        XCTAssertNil(MumboMessageQuickEditResolver.latestEditableMessage(in: [], localIdentity: "alice"))
    }

    func testLatestEditableMessageSelectsNewestEligibleAndSkipsIneligibleEntries() {
        let olderEligible = makeMessage(senderID: "alice", serverMessageID: "srv-1", body: "first editable")
        let newestEligible = makeMessage(senderID: "alice", serverMessageID: "srv-2", body: "second editable")
        let otherSender = makeMessage(senderID: "bob", serverMessageID: "srv-3", body: "bob message")
        let missingServerID = makeMessage(senderID: "alice", serverMessageID: nil, body: "local only")
        let blankServerID = makeMessage(senderID: "alice", serverMessageID: "   ", body: "blank server id")
        let sendingEcho = makeMessage(senderID: "alice", serverMessageID: "srv-4", body: "sending", deliveryState: .sending)
        let failedEcho = makeMessage(senderID: "alice", serverMessageID: "srv-5", body: "failed", deliveryState: .failed)
        let deleted = makeMessage(senderID: "alice", serverMessageID: "srv-6", body: "deleted", deletedAt: Date())
        let systemEvent = makeMessage(senderID: "alice", serverMessageID: "srv-7", body: "joined", kind: .systemEvent)
        let whitespaceOnly = makeMessage(senderID: "alice", serverMessageID: "srv-8", body: "   \n  ")
        let imageOnly = makeMessage(senderID: "alice", serverMessageID: "srv-9", body: "", attachmentIDs: ["att-1"])

        let timeline = [
            olderEligible,
            newestEligible,
            otherSender,
            missingServerID,
            blankServerID,
            sendingEcho,
            failedEcho,
            deleted,
            systemEvent,
            whitespaceOnly,
            imageOnly
        ]

        XCTAssertEqual(
            MumboMessageQuickEditResolver.latestEditableMessage(in: timeline, localIdentity: "alice"),
            newestEligible
        )
    }

    func testLatestEditableMessageSupportsDirectMessagesAndTreeBroadcasts() {
        let dm = makeMessage(
            senderID: "alice",
            serverMessageID: "dm-1",
            body: "hey there",
            kind: .directMessage
        )
        XCTAssertEqual(
            MumboMessageQuickEditResolver.latestEditableMessage(in: [dm], localIdentity: "alice"),
            dm
        )

        let broadcast = makeMessage(
            senderID: "alice",
            serverMessageID: "bc-1",
            body: "announcement",
            kind: .treeBroadcast
        )
        XCTAssertEqual(
            MumboMessageQuickEditResolver.latestEditableMessage(in: [broadcast], localIdentity: "alice"),
            broadcast
        )
    }

    func testShouldSubmitEditDetectsNoOpAfterTrimming() {
        XCTAssertFalse(MumboMessageQuickEditResolver.shouldSubmitEdit(draft: "hello", originalBody: "hello"))
        XCTAssertFalse(MumboMessageQuickEditResolver.shouldSubmitEdit(draft: "  hello \n", originalBody: "hello"))
        XCTAssertFalse(MumboMessageQuickEditResolver.shouldSubmitEdit(draft: "hello", originalBody: "\thello  "))
        XCTAssertTrue(MumboMessageQuickEditResolver.shouldSubmitEdit(draft: "hello!", originalBody: "hello"))
        XCTAssertTrue(MumboMessageQuickEditResolver.shouldSubmitEdit(draft: "updated line", originalBody: "hello"))
    }

    // MARK: - Key Precedence Matrices

    func testActionForArrowKeyBackwardCompatibilityAndPrecedence() {
        // Backward-compatible 3-argument callers
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(isUp: true, hasMarkedText: false, isMentionPopoverOpen: false),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(isUp: true, hasMarkedText: false, isMentionPopoverOpen: true),
            .moveSelectionUp
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(isUp: false, hasMarkedText: false, isMentionPopoverOpen: true),
            .moveSelectionDown
        )

        // IME wins over mention popover and quick edit
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: true,
                isMentionPopoverOpen: true,
                isComposerEmpty: true,
                hasPendingAttachments: false,
                isEditingMessage: false,
                isReplyingToMessage: false,
                hasEditableMessage: true
            ),
            .passThrough
        )

        // Mention popover wins over quick edit
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: true,
                isComposerEmpty: true,
                hasPendingAttachments: false,
                isEditingMessage: false,
                isReplyingToMessage: false,
                hasEditableMessage: true
            ),
            .moveSelectionUp
        )

        // All guards satisfied triggers quick edit on Up only
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                hasPendingAttachments: false,
                isEditingMessage: false,
                isReplyingToMessage: false,
                hasEditableMessage: true
            ),
            .editLastMessage
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: false,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                hasPendingAttachments: false,
                isEditingMessage: false,
                isReplyingToMessage: false,
                hasEditableMessage: true
            ),
            .passThrough
        )

        // Each guard individually blocks quick edit
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: false,
                hasEditableMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                hasPendingAttachments: true,
                hasEditableMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                isEditingMessage: true,
                hasEditableMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                isReplyingToMessage: true,
                hasEditableMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: false,
                isMentionPopoverOpen: false,
                isComposerEmpty: true,
                hasEditableMessage: false
            ),
            .passThrough
        )
    }

    func testActionForEscapeKeyBackwardCompatibilityAndPrecedence() {
        // Backward-compatible callers
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: true, isQuickLookOpen: false),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: true),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: false),
            .dismissFocus
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: false, isMentionPopoverOpen: true),
            .dismissCompletion
        )

        // IME > Quick Look > @mention > cancelEdit > dismissFocus
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(
                hasMarkedText: true,
                isQuickLookOpen: false,
                isMentionPopoverOpen: true,
                isEditingMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(
                hasMarkedText: false,
                isQuickLookOpen: true,
                isMentionPopoverOpen: true,
                isEditingMessage: true
            ),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(
                hasMarkedText: false,
                isQuickLookOpen: false,
                isMentionPopoverOpen: true,
                isEditingMessage: true
            ),
            .dismissCompletion
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(
                hasMarkedText: false,
                isQuickLookOpen: false,
                isMentionPopoverOpen: false,
                isEditingMessage: true
            ),
            .cancelEdit
        )
    }

    // MARK: - macOS NSTextView Wiring & Focus Retention

    #if os(macOS)
    @MainActor
    private func makeFocusedTextView() -> (NSWindow, PasteInterceptingNSTextView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = PasteInterceptingNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
        textView.isEditable = true
        textView.isSelectable = true
        window.contentView = textView
        XCTAssertTrue(window.makeFirstResponder(textView))
        return (window, textView)
    }

    @MainActor
    func testMacOSMoveUpTriggersQuickEditOnlyWhenEligible() {
        let (_, textView) = makeFocusedTextView()
        var quickEditCount = 0
        var mentionActions: [MumboComposerKeyAction] = []
        var mentionOpen = false
        var isEditing = false
        var canQuickEdit = true

        textView.isMentionPopoverOpenProvider = { mentionOpen }
        textView.isEditingMessageProvider = { isEditing }
        textView.canQuickEditLastMessageProvider = { canQuickEdit }
        textView.onQuickEditLastMessage = { quickEditCount += 1 }
        textView.onMentionKeyAction = { mentionActions.append($0) }

        // Empty & eligible -> quick edit fires
        textView.string = ""
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)
        XCTAssertTrue(mentionActions.isEmpty)

        // Non-empty live text -> does NOT trigger quick edit
        textView.string = "draft in progress"
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)

        // Mention popover open -> mention navigation wins over quick edit
        textView.string = ""
        mentionOpen = true
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)
        XCTAssertEqual(mentionActions, [.moveSelectionUp])

        // Already editing -> does NOT re-trigger quick edit
        mentionOpen = false
        isEditing = true
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)

        // Not eligible -> does NOT trigger quick edit
        isEditing = false
        canQuickEdit = false
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)

        // Active IME marked text -> passes through without triggering quick edit or mention nav
        canQuickEdit = true
        mentionOpen = true
        textView.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        textView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(quickEditCount, 1)
        XCTAssertEqual(mentionActions, [.moveSelectionUp])
    }

    @MainActor
    func testMacOSCancelOperationCancelsEditWithoutDroppingFirstResponder() {
        let (window, textView) = makeFocusedTextView()
        var cancelEditCount = 0
        var dismissFocusCount = 0
        var mentionActions: [MumboComposerKeyAction] = []
        var quickLookOpen = false
        var mentionOpen = false
        var isEditing = true

        textView.isQuickLookOpenProvider = { quickLookOpen }
        textView.isMentionPopoverOpenProvider = { mentionOpen }
        textView.isEditingMessageProvider = { isEditing }
        textView.onCancelEdit = { cancelEditCount += 1 }
        textView.onDismissFocus = { dismissFocusCount += 1 }
        textView.onMentionKeyAction = { mentionActions.append($0) }

        // While editing -> cancels edit and keeps first responder
        textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cancelEditCount, 1)
        XCTAssertEqual(dismissFocusCount, 0)
        XCTAssertTrue(window.firstResponder === textView)

        // Mention popover open while editing -> dismisses mention first, does not cancel edit or drop focus
        mentionOpen = true
        textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cancelEditCount, 1)
        XCTAssertEqual(dismissFocusCount, 0)
        XCTAssertEqual(mentionActions, [.dismissCompletion])
        XCTAssertTrue(window.firstResponder === textView)

        // Quick Look open -> passes through without canceling edit or dropping focus
        mentionOpen = false
        quickLookOpen = true
        textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cancelEditCount, 1)
        XCTAssertEqual(dismissFocusCount, 0)
        XCTAssertTrue(window.firstResponder === textView)

        // Not editing / no overlays -> dismisses focus and resigns first responder
        quickLookOpen = false
        isEditing = false
        textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cancelEditCount, 1)
        XCTAssertEqual(dismissFocusCount, 1)
        XCTAssertFalse(window.firstResponder === textView)
    }
    #endif

    // MARK: - iOS / iPadOS Hardware Keyboard KeyCommands

    #if canImport(UIKit)
    @MainActor
    func testIOSKeyCommandsRespectQuickEditEditAndIMEState() {
        let textView = PasteInterceptingUITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 32))
        var mentionOpen = false
        var quickLookOpen = false
        var isEditing = false
        var canQuickEdit = true

        textView.isMentionPopoverOpenProvider = { mentionOpen }
        textView.isQuickLookOpenProvider = { quickLookOpen }
        textView.isEditingMessageProvider = { isEditing }
        textView.canQuickEditLastMessageProvider = { canQuickEdit }

        // Empty & eligible -> Up arrow command registered with priority, no Escape command
        textView.text = ""
        let initialCommands = textView.keyCommands ?? []
        let upCommand = initialCommands.first { $0.input == UIKeyCommand.inputUpArrow }
        XCTAssertNotNil(upCommand)
        XCTAssertEqual(upCommand?.wantsPriorityOverSystemBehavior, true)
        XCTAssertNil(initialCommands.first { $0.input == UIKeyCommand.inputEscape })

        // Non-empty without mention popover -> neither command registered
        textView.text = "hello"
        let nonEmptyCommands = textView.keyCommands ?? []
        XCTAssertNil(nonEmptyCommands.first { $0.input == UIKeyCommand.inputUpArrow })
        XCTAssertNil(nonEmptyCommands.first { $0.input == UIKeyCommand.inputEscape })

        // Editing mode -> Escape command registered, Up arrow omitted
        textView.text = "original"
        isEditing = true
        let editingCommands = textView.keyCommands ?? []
        XCTAssertNil(editingCommands.first { $0.input == UIKeyCommand.inputUpArrow })
        let escapeCommand = editingCommands.first { $0.input == UIKeyCommand.inputEscape }
        XCTAssertNotNil(escapeCommand)
        XCTAssertEqual(escapeCommand?.wantsPriorityOverSystemBehavior, true)

        // Quick Look open -> Escape omitted so Quick Look handles dismissal
        quickLookOpen = true
        XCTAssertNil((textView.keyCommands ?? []).first { $0.input == UIKeyCommand.inputEscape })

        // Mention popover open -> both Up arrow and Escape registered (when Quick Look closed)
        quickLookOpen = false
        isEditing = false
        mentionOpen = true
        textView.text = "@a"
        let mentionCommands = textView.keyCommands ?? []
        XCTAssertNotNil(mentionCommands.first { $0.input == UIKeyCommand.inputUpArrow })
        XCTAssertNotNil(mentionCommands.first { $0.input == UIKeyCommand.inputEscape })

        // Active IME composition -> composer does not inject Up or Escape overrides
        textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        if textView.markedTextRange != nil {
            let imeCommands = textView.keyCommands ?? []
            XCTAssertNil(imeCommands.first { $0.input == UIKeyCommand.inputUpArrow })
            XCTAssertNil(imeCommands.first { $0.input == UIKeyCommand.inputEscape })
        }
    }
    #endif
}
