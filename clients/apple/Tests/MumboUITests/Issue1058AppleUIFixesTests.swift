import CoreGraphics
import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class Issue1058AppleUIFixesTests: XCTestCase {
    private final class SpeakingStubURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path ?? ""
            let body: String
            switch path {
            case "/api/v1/server":
                body = #"{"name":"Studio","version":"1.0.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"server_id":"srv-ui1058"}"#
            case "/api/v1/channels":
                body = #"{"channels":[{"id":"root","name":"Lobby","description":"","position":0,"max_users":0,"temporary":false,"room_name":"mumbo-root","created_at":"2026-12-31T00:00:00Z"}]}"#
            case "/api/v1/presence":
                body = #"{"participants":[]}"#
            case "/api/v1/channels/root/token":
                body = #"{"url":"ws://127.0.0.1:7880","token":"jwt-speaking-test","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-31T01:00:00Z"}"#
            case "/api/v1/direct-messages":
                body = #"{"conversations":[]}"#
            default:
                body = #"{"messages":[],"has_more":false}"#
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    // MARK: - 1. Stuck Sidebar Speaking Glow

    @MainActor
    func testSidebarSpeakingGlowClearsImmediatelyWithoutRegeneratingParticipants() async throws {
        let suiteName = "com.mumbo.tests.issue1058.speaking.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockVoiceTransport()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeakingStubURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            serverLatencyPollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.onTermination = { _ in }
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Studio",
            baseURLString: "https://studio.example.test",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .talking,
                isSelf: true,
                audioLevel: 0.68
            )
        ]

        // Snapshot both structural and telemetry-baked participants while Alice is speaking.
        let structuralAlice = try XCTUnwrap(store.structuralParticipantsByChannel["root"]?.first(where: { $0.id == "alice" }))
        let bakedTalkingAlice = try XCTUnwrap(store.participantsByChannel["root"]?.first(where: { $0.id == "alice" }))
        XCTAssertEqual(structuralAlice.talkingState, .passive)
        XCTAssertEqual(bakedTalkingAlice.talkingState, .talking)

        // While speaking, sidebar resolver and tray status agree on `true`.
        XCTAssertTrue(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: structuralAlice,
                audioTelemetry: store.audioTelemetry
            )
        )
        XCTAssertTrue(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: bakedTalkingAlice,
                audioTelemetry: store.audioTelemetry
            )
        )
        XCTAssertTrue(store.trayInput.isTalking)

        // Stop speaking ONLY in `audioTelemetry` without regenerating participant snapshots.
        store.audioTelemetry.updateParticipants([
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .passive,
                isSelf: true,
                audioLevel: 0.0
            )
        ])

        // Sidebar talking state must immediately become `false` even for the stale baked snapshot,
        // matching `TrayStatus`.
        XCTAssertFalse(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: structuralAlice,
                audioTelemetry: store.audioTelemetry
            )
        )
        XCTAssertFalse(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: bakedTalkingAlice,
                audioTelemetry: store.audioTelemetry
            ),
            "Live mode must never OR stale baked participant.talkingState == .talking"
        )
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .idle)
    }

    @MainActor
    func testChannelTreeTalkingStateResolverGatesMuteDeafenAndStaticPreviewFlag() {
        let telemetry = MumboAudioTelemetryStore()
        telemetry.updateParticipantLevels(["maya": 0.8], speakingIDs: ["maya"])

        let base = MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", talkingState: .talking)
        XCTAssertTrue(ChannelTreeTalkingStateResolver.isTalking(participant: base, audioTelemetry: telemetry))

        // Mute / deafen / local mute / server moderation always suppress talking even when telemetry reports speaking.
        let mutedCases: [MumboParticipant] = [
            MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", isMuted: true, talkingState: .talking),
            MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", isDeafened: true, talkingState: .talking),
            MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", isServerMuted: true, talkingState: .talking),
            MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", isServerDeafened: true, talkingState: .talking),
            MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", talkingState: .talking, isLocalMuted: true)
        ]
        for participant in mutedCases {
            XCTAssertFalse(
                ChannelTreeTalkingStateResolver.isTalking(participant: participant, audioTelemetry: telemetry)
            )
            XCTAssertFalse(
                ChannelTreeTalkingStateResolver.isTalking(
                    participant: participant,
                    audioTelemetry: nil,
                    allowStaticPreviewTalkingState: true
                )
            )
        }

        // Static talkingState is honored ONLY behind the explicit static-preview flag when audioTelemetry is absent.
        XCTAssertFalse(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: base,
                audioTelemetry: nil,
                allowStaticPreviewTalkingState: false
            )
        )
        XCTAssertTrue(
            ChannelTreeTalkingStateResolver.isTalking(
                participant: base,
                audioTelemetry: nil,
                allowStaticPreviewTalkingState: true
            )
        )
    }

    func testChannelTreeAndCaptureModeRegressionGuards() throws {
        let appleRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let channelTreeSource = try String(
            contentsOf: appleRoot.appendingPathComponent("Sources/MumboUI/ChannelTreeView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            channelTreeSource.contains(".animation(.easeOut(duration: 0.10), value: participant.effectiveIsTalking)"),
            "Stale participant.effectiveIsTalking animation must be removed from UserRowView"
        )
        XCTAssertFalse(
            channelTreeSource.contains("participant.talkingState == .talking || audioTelemetry.isSpeaking"),
            "LiveTalkingAvatarRowView must not OR stale participant.talkingState with audioTelemetry"
        )

        let captureSource = try String(
            contentsOf: appleRoot.appendingPathComponent("Sources/MumboApp/MumboReferenceCaptureMode.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(captureSource.contains("store.audioTelemetry.updateParticipants(mockTransport.participants)"))
    }

    // MARK: - 2. iOS Voice Toolbar Sizing (macOS 36 pt Unchanged)

    func testIOSToolbarLayoutMeetsHIG44PtWhileMacToolbarRemains36Pt() {
        XCTAssertGreaterThanOrEqual(MumboIOSToolbarLayout.pillHeight, 44)
        XCTAssertGreaterThanOrEqual(MumboIOSToolbarLayout.buttonSlotWidth, 44)
        XCTAssertEqual(MumboIOSToolbarLayout.pillHeight, 44)
        XCTAssertEqual(MumboIOSToolbarLayout.buttonSlotWidth, 44)
        XCTAssertEqual(MumboIOSToolbarLayout.pillRadius, 22)
        XCTAssertEqual(MumboIOSToolbarLayout.pillWidth(itemCount: 3), 132)
        XCTAssertEqual(MumboIOSToolbarLayout.buttonCenterX(at: 0), 22)
        XCTAssertEqual(MumboIOSToolbarLayout.buttonCenterX(at: 1), 66)
        XCTAssertEqual(MumboIOSToolbarLayout.buttonCenterX(at: 2), 110)

        // macOS layout remains 100% unchanged at 36 pt.
        XCTAssertEqual(MumboMacToolbarLayout.pillHeight, 36)
        XCTAssertEqual(MumboMacToolbarLayout.buttonSlotWidth, 36)
        XCTAssertEqual(MumboMacToolbarLayout.pillRadius, 18)
    }

    func testRootViewUsesNativeIOS26ToolbarGroupAndSpacerWhilePreservingMacOS() throws {
        let rootViewURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MumboUI/MumboRootView.swift")
        let source = try String(contentsOf: rootViewURL, encoding: .utf8)
        XCTAssertTrue(source.contains("participantsByChannel: store.structuralParticipantsByChannel"))
        XCTAssertTrue(source.contains("ToolbarItemGroup(placement: .primaryAction)"))
        XCTAssertTrue(source.contains("ToolbarSpacer(.fixed, placement: .primaryAction)"))
        XCTAssertTrue(source.contains("#if compiler(>=6.2)"))
        XCTAssertTrue(source.contains("if #available(iOS 26.0, *)"))
        XCTAssertTrue(source.contains("MumboIOSToolbarLayout.pillHeight"))
        XCTAssertTrue(source.contains("MumboMacToolbarLayout.pillHeight"))
    }

    // MARK: - 3. Borderless, Timestamp-Free Sticky Sender ID Pill

    func testStickySenderPillIsBorderlessAndTimestampFree() throws {
        XCTAssertFalse(MumboChatHeaderMetrics.showsPillBorderStroke)
        XCTAssertFalse(MumboChatHeaderMetrics.showsPillTimestamp)

        let messagesViewURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MumboUI/MessagesView.swift")
        let source = try String(contentsOf: messagesViewURL, encoding: .utf8)

        // Extract `ChatGlassCapsuleModifier` block and verify zero `.strokeBorder` overlay.
        let modifierRange = try XCTUnwrap(source.range(of: "private struct ChatGlassCapsuleModifier: ViewModifier"))
        let afterModifier = source[modifierRange.lowerBound...]
        let endRange = try XCTUnwrap(afterModifier.range(of: "private struct IMessageEntranceModifier: ViewModifier"))
        let modifierSource = String(afterModifier[..<endRange.lowerBound])
        XCTAssertFalse(
            modifierSource.contains(".strokeBorder("),
            "ChatGlassCapsuleModifier must not overlay .strokeBorder on sticky sender pills"
        )

        // Extract `stickyGroupHeader` and verify zero inline `group.startedAt` timestamp.
        let headerRange = try XCTUnwrap(source.range(of: "private func stickyGroupHeader("))
        let afterHeader = source[headerRange.lowerBound...]
        let headerEndRange = try XCTUnwrap(afterHeader.range(of: "private func avatarInitial("))
        let headerSource = String(afterHeader[..<headerEndRange.lowerBound])
        XCTAssertFalse(
            headerSource.contains("Text(group.startedAt, style: .time)"),
            "stickyGroupHeader must omit inline timestamp from the sender ID pill"
        )

        // Centered 15-minute separators and swipe timestamps must remain intact.
        XCTAssertTrue(source.contains("timeSeparatorHeader(for: group.startedAt)"))
        XCTAssertTrue(source.contains("swipeRevealOffset"))
    }

    // MARK: - 4. Jump-to-Bottom Auto-Hide Policy & Hysteresis

    func testScrollBottomPolicyHysteresisAutoHideShortAndEmptyContent() {
        // Empty timeline always hides regardless of scroll distance.
        XCTAssertEqual(
            MumboScrollBottomPolicy.evaluate(
                distanceFromBottom: 600,
                hasVisibleMessages: false,
                currentlyShowingButton: true
            ),
            .atBottom
        )

        // Short content fitting inside viewport always hides regardless of stale distance.
        XCTAssertEqual(
            MumboScrollBottomPolicy.evaluate(
                distanceFromBottom: 400,
                hasVisibleMessages: true,
                contentFitsInViewport: true,
                currentlyShowingButton: true
            ),
            .atBottom
        )
        XCTAssertEqual(
            MumboScrollBottomPolicy.distanceFromBottom(
                contentHeight: 240,
                visibleMaxY: 300,
                containerHeight: 600,
                topInset: 0,
                bottomInset: 60
            ),
            0
        )

        // Start at bottom -> hidden & locked.
        let atBottom = MumboScrollBottomPolicy.evaluate(
            distanceFromBottom: 0,
            hasVisibleMessages: true,
            currentlyShowingButton: false
        )
        XCTAssertFalse(atBottom.showsJumpToBottom)
        XCTAssertTrue(atBottom.isLockedToBottom)

        // Scroll up inside hysteresis band (24, 120] while hidden -> stays hidden.
        let midScrollUp = MumboScrollBottomPolicy.evaluate(
            distanceFromBottom: 80,
            hasVisibleMessages: true,
            currentlyShowingButton: false
        )
        XCTAssertFalse(midScrollUp.showsJumpToBottom)
        XCTAssertFalse(midScrollUp.isLockedToBottom)

        // Scroll up past showThreshold (120) -> reveals jump-to-bottom button.
        let farUp = MumboScrollBottomPolicy.evaluate(
            distanceFromBottom: 121,
            hasVisibleMessages: true,
            currentlyShowingButton: false
        )
        XCTAssertTrue(farUp.showsJumpToBottom)
        XCTAssertFalse(farUp.isLockedToBottom)

        // Scroll down into hysteresis band while visible -> remains visible without flicker.
        let midScrollDown = MumboScrollBottomPolicy.evaluate(
            distanceFromBottom: 60,
            hasVisibleMessages: true,
            currentlyShowingButton: true
        )
        XCTAssertTrue(midScrollDown.showsJumpToBottom)
        XCTAssertFalse(midScrollDown.isLockedToBottom)

        // Scroll down to <= hideThreshold (24) -> auto-hides immediately and re-locks.
        for bottomDistance: CGFloat in [24, 12, 1, 0] {
            let settled = MumboScrollBottomPolicy.evaluate(
                distanceFromBottom: bottomDistance,
                hasVisibleMessages: true,
                currentlyShowingButton: true
            )
            XCTAssertFalse(settled.showsJumpToBottom, "Expected auto-hide at distance \(bottomDistance)")
            XCTAssertTrue(settled.isLockedToBottom, "Expected bottom lock at distance \(bottomDistance)")
        }

        // Programmatic jump immediately hides and locks.
        XCTAssertEqual(MumboScrollBottomPolicy.stateAfterProgrammaticJumpToBottom(), .atBottom)

        // Quantized geometry distance with bottom safe-area inset (composer/keyboard).
        XCTAssertEqual(
            MumboScrollBottomPolicy.distanceFromBottom(
                contentHeight: 2000,
                visibleMaxY: 2072,
                containerHeight: 600,
                topInset: 0,
                bottomInset: 72
            ),
            0
        )
        XCTAssertEqual(
            MumboScrollBottomPolicy.distanceFromBottom(
                contentHeight: 2000,
                visibleMaxY: 1921.6,
                containerHeight: 600,
                topInset: 0,
                bottomInset: 72
            ),
            150
        )
        XCTAssertEqual(MumboScrollBottomPolicy.quantizedDistance(.nan), 0)
        XCTAssertEqual(MumboScrollBottomPolicy.quantizedDistance(-12.4), 0)
    }

    // MARK: - 5. Image Messages Reactions & Unified Context Menu

    func testImageContextMenuCompositionAcrossSingleStackGridAndEmptyBody() {
        let imageOnlyDescriptor = MumboMessageBubbleMenuDescriptor(
            messageID: UUID(),
            isSystemEvent: false,
            isDeleted: false,
            fullBody: "",
            showsMessageActions: true,
            onCopy: { _ in },
            onToggleReaction: { _ in },
            onMoreEmoji: {},
            onReply: {},
            onEdit: {},
            onDelete: {},
            onShowReadBy: {}
        )

        // Single image-only message: omits Copy Text while preserving Copy Image + full message actions.
        let singleItems = IMessagePhotoContextMenuItems.resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: nil,
            bubbleMenu: imageOnlyDescriptor
        )
        XCTAssertEqual(singleItems.copyTextAction, .none)
        XCTAssertTrue(singleItems.showsCopyImage)
        XCTAssertTrue(singleItems.showsOpenInQuickLook)
        XCTAssertNil(singleItems.layoutToggle)
        XCTAssertEqual(singleItems.quickReactionEmojis, MumboReactionPolicy.quickEmojis)
        XCTAssertTrue(singleItems.showsMoreEmoji)
        XCTAssertTrue(singleItems.showsReply)
        XCTAssertTrue(singleItems.showsEdit)
        XCTAssertTrue(singleItems.showsReadBy)
        XCTAssertTrue(singleItems.showsDelete)

        // Multi-image stack mode adds Show as Grid alongside full reactions & message actions.
        let stackItems = IMessagePhotoContextMenuItems.resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: .showAsGrid,
            bubbleMenu: imageOnlyDescriptor
        )
        XCTAssertEqual(stackItems.layoutToggle, .showAsGrid)
        XCTAssertEqual(stackItems.copyTextAction, .none)
        XCTAssertEqual(stackItems.quickReactionEmojis, MumboReactionPolicy.quickEmojis)
        XCTAssertTrue(stackItems.showsReply)
        XCTAssertTrue(stackItems.showsDelete)
        XCTAssertTrue(stackItems.showsCopyImage)

        // Multi-image grid tile adds Show as Stack alongside full reactions & message actions.
        let gridItems = IMessagePhotoContextMenuItems.resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: .showAsStack,
            bubbleMenu: imageOnlyDescriptor
        )
        XCTAssertEqual(gridItems.layoutToggle, .showAsStack)
        XCTAssertEqual(gridItems.quickReactionEmojis, MumboReactionPolicy.quickEmojis)
        XCTAssertTrue(gridItems.showsMoreEmoji)
        XCTAssertTrue(gridItems.showsReply)
        XCTAssertTrue(gridItems.showsReadBy)
        XCTAssertTrue(gridItems.showsDelete)

        // Text + image message includes Copy Text alongside Copy Image.
        let captionedDescriptor = MumboMessageBubbleMenuDescriptor(
            messageID: UUID(),
            isSystemEvent: false,
            isDeleted: false,
            fullBody: "Sunset from studio",
            showsMessageActions: true,
            onCopy: { _ in },
            onToggleReaction: { _ in },
            onMoreEmoji: {},
            onReply: {},
            onEdit: nil,
            onDelete: nil,
            onShowReadBy: {}
        )
        let captionedItems = IMessagePhotoContextMenuItems.resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: nil,
            bubbleMenu: captionedDescriptor
        )
        XCTAssertEqual(captionedItems.copyTextAction, .copyFullMessage("Sunset from studio"))
        XCTAssertTrue(captionedItems.showsCopyImage)
        XCTAssertFalse(captionedItems.showsEdit)
        XCTAssertFalse(captionedItems.showsDelete)
        XCTAssertTrue(captionedItems.showsReply)
        XCTAssertTrue(captionedItems.showsReadBy)

        // Expired image hides image copy/Quick Look but still allows reactions, reply, and delete.
        let expiredItems = IMessagePhotoContextMenuItems.resolve(
            isExpired: true,
            canOpenQuickLook: false,
            layoutToggle: .showAsStack,
            bubbleMenu: imageOnlyDescriptor
        )
        XCTAssertFalse(expiredItems.showsCopyImage)
        XCTAssertFalse(expiredItems.showsOpenInQuickLook)
        XCTAssertEqual(expiredItems.layoutToggle, .showAsStack)
        XCTAssertEqual(expiredItems.quickReactionEmojis, MumboReactionPolicy.quickEmojis)
        XCTAssertTrue(expiredItems.showsReply)
        XCTAssertTrue(expiredItems.showsDelete)
    }

    @MainActor
    func testImageOnlyMessageWithReactionsAndQuickPickerRendersCleanly() {
        let descriptor = MumboMessageBubbleMenuDescriptor(
            messageID: UUID(),
            isSystemEvent: false,
            isDeleted: false,
            fullBody: "",
            showsMessageActions: true,
            onCopy: { _ in },
            onToggleReaction: { _ in },
            onMoreEmoji: {},
            onReply: {},
            onDelete: {},
            onShowReadBy: {}
        )
        let photoView = IMessagePhotoStackView(
            attachmentIDs: ["att-1", "att-2"],
            isOutgoing: false,
            bubbleMenu: descriptor
        )
        let pillsView = MumboReactionPillsView(
            reactions: [
                MumboReactionSummary(emoji: "👍", count: 2, reactedByMe: true),
                MumboReactionSummary(emoji: "🎉", count: 1, reactedByMe: false)
            ],
            alignment: .leading,
            onToggle: { _ in },
            onAddReaction: {}
        )
        let combined = VStack(alignment: .leading, spacing: 4) {
            photoView
            pillsView
        }
        .frame(width: 300)

        XCTAssertNotNil(ImageRenderer(content: combined).cgImage)

        let picker = MumboQuickReactionPickerView(
            activeEmojis: ["👍"],
            onSelectEmoji: { _ in }
        )
        XCTAssertNotNil(ImageRenderer(content: picker).cgImage)
    }
}
