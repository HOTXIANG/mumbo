import CoreGraphics
import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class IMessageChatAndStackTests: XCTestCase {
    private func makeMessage(
        id: UUID = UUID(),
        senderID: String = "alice",
        senderName: String = "Alice",
        body: String = "Hello",
        sentAt: Date = Date(timeIntervalSince1970: 1_760_000_000),
        deliveryState: MumboChatMessage.DeliveryState = .sent,
        failureReason: String? = nil,
        attachmentIDs: [String] = []
    ) -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            clientMsgID: id.uuidString,
            senderID: senderID,
            senderName: senderName,
            channelID: "ch-1",
            body: body,
            deliveryState: deliveryState,
            failureReason: failureReason,
            attachmentIDs: attachmentIDs,
            sentAt: sentAt
        )
    }

    // MARK: - Bubble Position Classification & Tail Suppression

    func testBubblePositionClassificationAcrossRunLengths() {
        XCTAssertEqual(IMessageBubblePosition.classifyGroup([]), [])

        let one = [makeMessage(body: "One")]
        XCTAssertEqual(IMessageBubblePosition.classifyGroup(one), [.single])

        let two = [makeMessage(body: "1"), makeMessage(body: "2")]
        XCTAssertEqual(IMessageBubblePosition.classifyGroup(two), [.first, .last])

        let three = [makeMessage(body: "1"), makeMessage(body: "2"), makeMessage(body: "3")]
        XCTAssertEqual(IMessageBubblePosition.classifyGroup(three), [.first, .middle, .last])

        let five = (0..<5).map { makeMessage(body: "\($0)") }
        XCTAssertEqual(
            IMessageBubblePosition.classifyGroup(five),
            [.first, .middle, .middle, .middle, .last]
        )

        // Tail visibility rules including suppression before trailing image attachments.
        XCTAssertTrue(IMessageBubblePosition.effectiveShowsTail(position: .single, hasTrailingAttachments: false))
        XCTAssertFalse(IMessageBubblePosition.effectiveShowsTail(position: .single, hasTrailingAttachments: true))
        XCTAssertTrue(IMessageBubblePosition.effectiveShowsTail(position: .last, hasTrailingAttachments: false))
        XCTAssertFalse(IMessageBubblePosition.effectiveShowsTail(position: .last, hasTrailingAttachments: true))
        XCTAssertFalse(IMessageBubblePosition.effectiveShowsTail(position: .first, hasTrailingAttachments: false))
        XCTAssertFalse(IMessageBubblePosition.effectiveShowsTail(position: .middle, hasTrailingAttachments: false))
    }

    // MARK: - Corner Radii & Bubble Shape Geometry

    func testCanonicalBubbleMetricsAndCornerRadii() {
        XCTAssertEqual(IMessageBubbleMetrics.outerCornerRadius, 18)
        XCTAssertGreaterThanOrEqual(IMessageBubbleMetrics.outerCornerRadius, 16)
        XCTAssertEqual(IMessageBubbleMetrics.groupedCornerRadius, 5)
        XCTAssertEqual(IMessageBubbleMetrics.tailWidth, 7)
        XCTAssertEqual(IMessageBubbleMetrics.tailHeight, 11)
        XCTAssertEqual(IMessageBubbleMetrics.timestampGapInterval, 900)
        XCTAssertEqual(MumboMessageGrouper.defaultWindowSeconds, IMessageBubbleMetrics.timestampGapInterval)
        XCTAssertEqual(IMessageBubbleMetrics.swipeTimestampRevealMax, 56)

        // Uniform 4-corner radii across all positions and sides (Apple-First v2 benchmark).
        let uniform18 = IMessageCornerRadii.uniform(radius: 18)
        XCTAssertEqual(uniform18, IMessageCornerRadii(topLeading: 18, topTrailing: 18, bottomLeading: 18, bottomTrailing: 18))

        for side: IMessageBubbleSide in [.trailing, .leading] {
            for position in IMessageBubblePosition.allCases {
                let resolved = IMessageCornerRadii.resolve(position: position, side: side)
                XCTAssertEqual(resolved, uniform18, "Expected uniform 18pt corners for \(position) \(side)")
                XCTAssertEqual(resolved.topLeading, resolved.topTrailing)
                XCTAssertEqual(resolved.topTrailing, resolved.bottomLeading)
                XCTAssertEqual(resolved.bottomLeading, resolved.bottomTrailing)
            }
        }

        // Custom outerRadius also produces identical corners on all four corners.
        XCTAssertEqual(
            IMessageCornerRadii.resolve(position: .middle, side: .leading, outerRadius: 20, groupedRadius: 4),
            IMessageCornerRadii.uniform(radius: 20)
        )
    }

    func testBubbleShapeProducesValidFinitePathsForAllPositionsSidesAndRTL() {
        let rect = CGRect(x: 20, y: 10, width: 180, height: 42)
        let directions: [LayoutDirection] = [.leftToRight, .rightToLeft]
        let sides: [IMessageBubbleSide] = [.leading, .trailing]

        for direction in directions {
            for side in sides {
                for position in IMessageBubblePosition.allCases {
                    let shape = IMessageBubbleShape(
                        position: position,
                        side: side,
                        layoutDirection: direction
                    )
                    let path = shape.path(in: rect)
                    XCTAssertFalse(path.isEmpty)
                    let bounds = path.boundingRect
                    XCTAssertTrue(bounds.origin.x.isFinite)
                    XCTAssertTrue(bounds.origin.y.isFinite)
                    XCTAssertTrue(bounds.size.width.isFinite)
                    XCTAssertTrue(bounds.size.height.isFinite)
                    XCTAssertGreaterThan(bounds.height, rect.height - 2)

                    if position.showsTail {
                        XCTAssertGreaterThan(
                            bounds.width,
                            rect.width + IMessageBubbleMetrics.tailWidth - 1.5,
                            "Tail should extend outward for \(position) \(side) \(direction)"
                        )
                        if shape.placesTailOnPhysicalRight {
                            XCTAssertGreaterThan(bounds.maxX, rect.maxX + 4)
                            XCTAssertGreaterThanOrEqual(bounds.minX, rect.minX - 0.5)
                        } else {
                            XCTAssertLessThan(bounds.minX, rect.minX - 4)
                            XCTAssertLessThanOrEqual(bounds.maxX, rect.maxX + 0.5)
                        }
                    } else {
                        XCTAssertEqual(bounds.width, rect.width, accuracy: 0.5)
                    }

                    // InsettableShape reduces bounding width/height cleanly.
                    let insetPath = shape.inset(by: 1.0).path(in: rect)
                    XCTAssertFalse(insetPath.isEmpty)
                    XCTAssertTrue(insetPath.boundingRect.width.isFinite)
                }
            }
        }

        // Degenerate rects return empty finite paths safely.
        let emptyShape = IMessageBubbleShape(position: .single, side: .trailing)
        XCTAssertTrue(emptyShape.path(in: .zero).isEmpty)
        XCTAssertTrue(emptyShape.path(in: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 20)).isEmpty)
    }

    // MARK: - Centered Time Separators & Delivery Captions

    @MainActor
    func testTimeSeparatorThresholdsAndFormatting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14, minute: 0))!

        // First message always shows a separator.
        XCTAssertTrue(
            IMessageTimeSeparatorHelper.shouldShowSeparator(
                previousDate: nil,
                currentDate: base,
                calendar: calendar
            )
        )

        // 14m59s gap stays grouped under same separator.
        let shortGap = base.addingTimeInterval(899)
        XCTAssertFalse(
            IMessageTimeSeparatorHelper.shouldShowSeparator(
                previousDate: base,
                currentDate: shortGap,
                calendar: calendar
            )
        )

        // Exactly 15m (900s) gap triggers centered separator.
        let exactGap = base.addingTimeInterval(900)
        XCTAssertTrue(
            IMessageTimeSeparatorHelper.shouldShowSeparator(
                previousDate: base,
                currentDate: exactGap,
                calendar: calendar
            )
        )

        // Day boundary triggers separator even across a short interval (e.g., 2 minutes).
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 23, minute: 59))!
        let nextDay = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 0, minute: 1))!
        XCTAssertTrue(
            IMessageTimeSeparatorHelper.shouldShowSeparator(
                previousDate: lateNight,
                currentDate: nextDay,
                calendar: calendar
            )
        )

        // Grouping and centered time separators agree 1:1 at 899 s, 900 s, and midnight crossings.
        let gBase = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "0", sentAt: base)
        let g899 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "899", sentAt: shortGap)
        let g900 = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "900", sentAt: exactGap)
        let gNight = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "night", sentAt: lateNight)
        let gNext = MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "next", sentAt: nextDay)

        let grouped899 = MumboMessageGrouper.group([gBase, g899], calendar: calendar)
        XCTAssertEqual(grouped899.count, 1)
        XCTAssertEqual(MumboMessageTimelineMemoizer.computeTimeSeparatorIDs(for: grouped899, calendar: calendar).count, 1)

        let grouped900 = MumboMessageGrouper.group([gBase, g900], calendar: calendar)
        XCTAssertEqual(grouped900.count, 2)
        XCTAssertEqual(MumboMessageTimelineMemoizer.computeTimeSeparatorIDs(for: grouped900, calendar: calendar).count, 2)

        let groupedMidnight = MumboMessageGrouper.group([gNight, gNext], calendar: calendar)
        XCTAssertEqual(groupedMidnight.count, 2)
        XCTAssertEqual(MumboMessageTimelineMemoizer.computeTimeSeparatorIDs(for: groupedMidnight, calendar: calendar).count, 2)

        let enUS = Locale(identifier: "en_US_POSIX")
        let todayLabel = IMessageTimeSeparatorHelper.formattedSeparatorLabel(
            for: base,
            relativeTo: base.addingTimeInterval(600),
            calendar: calendar,
            locale: enUS
        )
        XCTAssertTrue(todayLabel.hasPrefix("Today "))

        let yesterdayLabel = IMessageTimeSeparatorHelper.formattedSeparatorLabel(
            for: base.addingTimeInterval(-86_400),
            relativeTo: base,
            calendar: calendar,
            locale: enUS
        )
        XCTAssertTrue(yesterdayLabel.hasPrefix("Yesterday "))

        let hoverLabel = IMessageTimeSeparatorHelper.formattedHoverTimestamp(for: base, locale: enUS)
        XCTAssertFalse(hoverLabel.isEmpty)
    }

    func testDeliveryCaptionResolution() {
        let olderSent = makeMessage(senderID: "me", deliveryState: .sent)
        let latestSent = makeMessage(senderID: "me", deliveryState: .sent)
        let sending = makeMessage(senderID: "me", deliveryState: .sending)
        let failedDefault = makeMessage(senderID: "me", deliveryState: .failed, failureReason: nil)
        let failedCustom = makeMessage(senderID: "me", deliveryState: .failed, failureReason: "Offline")
        let incomingSent = makeMessage(senderID: "other", deliveryState: .sent)

        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: olderSent, isMine: true, latestSentOutgoingMessageID: latestSent.id),
            .none
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: latestSent, isMine: true, latestSentOutgoingMessageID: latestSent.id),
            .delivered
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: incomingSent, isMine: false, latestSentOutgoingMessageID: latestSent.id),
            .none
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: sending, isMine: true, latestSentOutgoingMessageID: latestSent.id),
            .sending
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: failedDefault, isMine: true, latestSentOutgoingMessageID: latestSent.id),
            .failed(reason: "Not sent")
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(for: failedCustom, isMine: true, latestSentOutgoingMessageID: latestSent.id),
            .failed(reason: "Offline")
        )

        // Read receipts: channel "Read by N" excluding self, and DM "Read".
        let chMsg1 = MumboChatMessage(
            id: UUID(),
            clientMsgID: "c1",
            serverMessageID: "srv-1",
            seq: 1,
            senderID: "me",
            senderName: "Me",
            channelID: "ch-1",
            body: "Hi team",
            deliveryState: .sent,
            kind: .channel,
            sentAt: Date()
        )
        let chMsg2 = MumboChatMessage(
            id: UUID(),
            clientMsgID: "c2",
            serverMessageID: "srv-2",
            seq: 2,
            senderID: "me",
            senderName: "Me",
            channelID: "ch-1",
            body: "Second",
            deliveryState: .sent,
            kind: .channel,
            sentAt: Date()
        )
        let cursors = [
            MumboReadCursor(identity: "me", channelID: "ch-1", lastReadMessageID: "srv-2", lastReadSeq: 2, unreadCount: 0, updatedAt: "2026-12-26T00:00:00Z"),
            MumboReadCursor(identity: "alice", channelID: "ch-1", lastReadMessageID: "srv-2", lastReadSeq: 2, unreadCount: 0, updatedAt: "2026-12-26T00:00:01Z"),
            MumboReadCursor(identity: "bob", channelID: "ch-1", lastReadMessageID: "srv-2", lastReadSeq: 2, unreadCount: 0, updatedAt: "2026-12-26T00:00:02Z")
        ]
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(
                for: chMsg1,
                isMine: true,
                latestSentOutgoingMessageID: chMsg2.id,
                channelReadCursors: cursors,
                localIdentity: "me",
                latestReadOutgoingMessageID: chMsg2.id
            ),
            .none
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(
                for: chMsg2,
                isMine: true,
                latestSentOutgoingMessageID: chMsg2.id,
                channelReadCursors: cursors,
                localIdentity: "me",
                latestReadOutgoingMessageID: chMsg2.id
            ),
            .readBy(count: 2)
        )

        let dmMsg = MumboChatMessage(
            id: UUID(),
            clientMsgID: "dm-1",
            serverMessageID: "dm-srv-5",
            seq: 5,
            senderID: "me",
            senderName: "Me",
            recipientID: "alice",
            channelID: "ch-1",
            body: "Ping",
            deliveryState: .sent,
            kind: .directMessage,
            sentAt: Date()
        )
        let peerReceipt = MumboPeerReadReceipt(identity: "alice", lastReadMessageID: "dm-srv-5", lastReadSeq: 5, updatedAt: "2026-12-26T00:00:05Z")
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(
                for: dmMsg,
                isMine: true,
                latestSentOutgoingMessageID: dmMsg.id,
                directPeerReceipt: peerReceipt,
                localIdentity: "me",
                latestReadOutgoingMessageID: dmMsg.id
            ),
            .read
        )
    }

    // MARK: - Photo Stack Gesture Lock & iMessage v2 Composer Layout

    func testPhotoStackGestureDeconflictionRules() {
        XCTAssertEqual(
            IMessagePhotoStackGestureLock.resolveDirection(translation: CGSize(width: 3, height: 2)),
            .undecided
        )
        XCTAssertEqual(
            IMessagePhotoStackGestureLock.resolveDirection(translation: CGSize(width: -18, height: 4)),
            .horizontal
        )
        XCTAssertEqual(
            IMessagePhotoStackGestureLock.resolveDirection(translation: CGSize(width: 4, height: 22)),
            .vertical
        )

        XCTAssertTrue(
            IMessagePhotoStackGestureLock.shouldAllowTimelineSwipe(
                isPointerInsideStack: false,
                isDraggingStack: false,
                dragStartInStackBounds: false
            )
        )
        XCTAssertFalse(
            IMessagePhotoStackGestureLock.shouldAllowTimelineSwipe(
                isPointerInsideStack: true,
                isDraggingStack: false,
                dragStartInStackBounds: false
            )
        )
        XCTAssertFalse(
            IMessagePhotoStackGestureLock.shouldAllowTimelineSwipe(
                isPointerInsideStack: false,
                isDraggingStack: true,
                dragStartInStackBounds: false
            )
        )
        XCTAssertFalse(
            IMessagePhotoStackGestureLock.shouldAllowTimelineSwipe(
                isPointerInsideStack: false,
                isDraggingStack: false,
                dragStartInStackBounds: true
            )
        )
    }

    func testIMessageV2ComposerLayoutRules() {
        XCTAssertEqual(
            MumboComposerLayout.plusMenuItems,
            [.goLive, .screenShare, .whipStream, .camera, .sendImage, .sendFile, .streams]
        )
        XCTAssertFalse(MumboComposerLayout.showsEmbeddedSendButton(canSubmit: false))
        XCTAssertTrue(MumboComposerLayout.showsEmbeddedSendButton(canSubmit: true))
        XCTAssertEqual(MumboChatStyle.composerEmbeddedSendButtonSize, 28)
        XCTAssertEqual(MumboChatStyle.composerPlusButtonSize, 36)
        XCTAssertEqual(MumboChatStyle.composerButtonSize, MumboChatStyle.composerFieldCornerRadius * 2)
        XCTAssertEqual(
            MumboChatStyle.composerSendButtonInset,
            MumboChatStyle.composerFieldCornerRadius - (MumboChatStyle.composerEmbeddedSendButtonSize / 2)
        )
        XCTAssertLessThan(MumboChatStyle.composerEmbeddedSendButtonSize, MumboChatStyle.composerFieldCornerRadius * 2)

        // "Send File" partitions raster images from unsupported non-image files cleanly.
        let urls = [
            URL(fileURLWithPath: "/tmp/photo.png"),
            URL(fileURLWithPath: "/tmp/shot.jpg"),
            URL(fileURLWithPath: "/tmp/vector.svg"),
            URL(fileURLWithPath: "/tmp/notes.pdf"),
            URL(fileURLWithPath: "/tmp/readme.txt")
        ]
        let partitioned = MumboComposerLayout.partitionFileSelection(urls)
        XCTAssertEqual(partitioned.supported.map(\.lastPathComponent), ["photo.png", "shot.jpg"])
        XCTAssertEqual(partitioned.unsupported.map(\.lastPathComponent), ["vector.svg", "notes.pdf", "readme.txt"])
        XCTAssertFalse(MumboComposerLayout.unsupportedFileNotice.isEmpty)
    }

    // MARK: - Photo Stack Metrics & State Machine

    func testPhotoStackMetricsInvariants() {
        XCTAssertEqual(IMessagePhotoStackMetrics.maxVisibleLayers, 4)
        XCTAssertEqual(IMessagePhotoStackMetrics.fanAnglesDegrees.count, IMessagePhotoStackMetrics.maxVisibleLayers)
        XCTAssertEqual(IMessagePhotoStackMetrics.layerOffsets.count, IMessagePhotoStackMetrics.maxVisibleLayers)
        XCTAssertEqual(IMessagePhotoStackMetrics.layerScales.count, IMessagePhotoStackMetrics.maxVisibleLayers)
        XCTAssertEqual(IMessagePhotoStackMetrics.singleImageInnerStrokeWidth, 0.75)
        XCTAssertEqual(IMessagePhotoStackMetrics.singleImageCornerRadius, 16)
        XCTAssertEqual(IMessagePhotoStackMetrics.swipeCommitThreshold, 48)
        XCTAssertEqual(IMessagePhotoStackMetrics.gridSpacing, 6)
        XCTAssertEqual(IMessagePhotoStackMetrics.gridCornerRadius, 12)

        // Top card sits flat at 0°.
        XCTAssertEqual(IMessagePhotoStackMetrics.fanAnglesDegrees[0], 0.0)

        // Background layers strictly within ±3°...6° with alternating sign.
        var previousSign = 0
        for layer in 1..<IMessagePhotoStackMetrics.fanAnglesDegrees.count {
            let angle = IMessagePhotoStackMetrics.fanAnglesDegrees[layer]
            let magnitude = abs(angle)
            XCTAssertGreaterThanOrEqual(magnitude, 3.0)
            XCTAssertLessThanOrEqual(magnitude, 6.0)
            let sign = angle > 0 ? 1 : -1
            if previousSign != 0 {
                XCTAssertEqual(sign, -previousSign, "Expected alternating fan tilt signs")
            }
            previousSign = sign
        }

        // Layer scales strictly decrease front-to-back.
        for i in 1..<IMessagePhotoStackMetrics.layerScales.count {
            XCTAssertLessThan(IMessagePhotoStackMetrics.layerScales[i], IMessagePhotoStackMetrics.layerScales[i - 1])
        }
    }

    func testPhotoStackCyclingSwipeThresholdsModeToggleAndReduceMotion() {
        var single = IMessagePhotoStackState(count: 1, initialMode: .grid)
        XCTAssertFalse(single.isStackable)
        XCTAssertEqual(single.mode, .stack)
        XCTAssertEqual(single.badgeText, "1 / 1")
        XCTAssertEqual(single.visibleLayerIndices, [0])
        single.toggleMode()
        XCTAssertEqual(single.mode, .stack)
        XCTAssertFalse(single.applySwipe(translationWidth: -120))
        XCTAssertEqual(single.activeIndex, 0)

        var stack = IMessagePhotoStackState(count: 6, initialIndex: 0)
        XCTAssertTrue(stack.isStackable)
        XCTAssertEqual(stack.mode, .stack)
        XCTAssertEqual(stack.badgeText, "1 / 6")
        XCTAssertEqual(stack.visibleLayerIndices, [0, 1, 2, 3])
        XCTAssertEqual(stack.accessibilitySummary, "Photo stack, 6 images, showing 1 of 6")

        // Swipe below 48pt threshold does not commit.
        XCTAssertFalse(stack.applySwipe(translationWidth: -47.9))
        XCTAssertEqual(stack.activeIndex, 0)
        XCTAssertFalse(stack.applySwipe(translationWidth: 47.9))
        XCTAssertEqual(stack.activeIndex, 0)

        // Swipe left >= 48pt advances forward and updates visible layers + badge.
        XCTAssertTrue(stack.applySwipe(translationWidth: -48))
        XCTAssertEqual(stack.activeIndex, 1)
        XCTAssertEqual(stack.badgeText, "2 / 6")
        XCTAssertEqual(stack.visibleLayerIndices, [1, 2, 3, 4])

        // Modular wrap backward from 0 -> 5.
        stack.stepBackward()
        XCTAssertEqual(stack.activeIndex, 0)
        XCTAssertTrue(stack.applySwipe(translationWidth: 64))
        XCTAssertEqual(stack.activeIndex, 5)
        XCTAssertEqual(stack.badgeText, "6 / 6")
        XCTAssertEqual(stack.visibleLayerIndices, [5, 0, 1, 2])

        // Modular wrap forward from 5 -> 0.
        stack.stepForward()
        XCTAssertEqual(stack.activeIndex, 0)

        // Toggle stack <-> grid.
        stack.toggleMode()
        XCTAssertEqual(stack.mode, .grid)
        stack.toggleMode()
        XCTAssertEqual(stack.mode, .stack)

        // Reduce Motion flattens all fan rotations to 0°.
        for layer in 0..<4 {
            XCTAssertEqual(IMessagePhotoStackState.rotationDegrees(forLayer: layer, reduceMotion: true), 0.0)
        }
        XCTAssertEqual(IMessagePhotoStackState.rotationDegrees(forLayer: 1, reduceMotion: false), -4.5)
    }

    func testPhotoStackStateClampsSafelyWhenAttachmentCountShrinks() {
        var stack = IMessagePhotoStackState(count: 4, initialIndex: 3, initialMode: .grid)
        XCTAssertEqual(stack.activeIndex, 3)
        XCTAssertEqual(stack.mode, .grid)

        // Shrinking 4 -> 2 while activeIndex == 3 clamps index to 1 and keeps valid indices.
        let shrunkTwo = stack.clamped(to: 2)
        XCTAssertEqual(shrunkTwo.count, 2)
        XCTAssertEqual(shrunkTwo.activeIndex, 1)
        XCTAssertEqual(shrunkTwo.mode, .grid)
        XCTAssertEqual(shrunkTwo.badgeText, "2 / 2")
        XCTAssertEqual(shrunkTwo.visibleLayerIndices, [1, 0])

        // Shrinking 4 -> 1 forces .stack mode and index 0.
        let shrunkOne = stack.clamped(to: 1)
        XCTAssertEqual(shrunkOne.count, 1)
        XCTAssertEqual(shrunkOne.activeIndex, 0)
        XCTAssertEqual(shrunkOne.mode, .stack)
        XCTAssertEqual(shrunkOne.visibleLayerIndices, [0])

        // Shrinking 4 -> 0 empties visibleLayerIndices safely with "0 / 0" badge.
        let shrunkZero = stack.clamped(to: 0)
        XCTAssertEqual(shrunkZero.count, 0)
        XCTAssertEqual(shrunkZero.activeIndex, 0)
        XCTAssertEqual(shrunkZero.mode, .stack)
        XCTAssertEqual(shrunkZero.badgeText, "0 / 0")
        XCTAssertTrue(shrunkZero.visibleLayerIndices.isEmpty)

        // Equal count preserves state verbatim.
        stack.stepForward()
        XCTAssertEqual(stack.clamped(to: 4), stack)
    }

    // MARK: - Typing Indicator & Reduce Motion Helpers

    func testTypingIndicatorAccessibilityAndMotionDegradation() {
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: []), "")
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Maya"]), "Maya typing")
        XCTAssertEqual(IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Maya", "Alex"]), "Maya and Alex typing")
        XCTAssertEqual(
            IMessageTypingIndicatorBubble.accessibilitySummary(for: ["Maya", "Alex", "Sam"]),
            "Maya, Alex, and 1 more typing"
        )
        XCTAssertEqual(
            IMessageTypingIndicatorBubble.accessibilitySummary(for: [" ", "Maya"]),
            "Maya typing"
        )

        // Normal motion produces oscillating upward wave offsets; Reduce Motion flattens to 0.
        let peakOffset = IMessageTypingIndicatorBubble.dotOffset(dotIndex: 0, timeSeconds: 0.24, reduceMotion: false)
        XCTAssertLessThan(peakOffset, 0)
        XCTAssertEqual(IMessageTypingIndicatorBubble.dotOffset(dotIndex: 0, timeSeconds: 0.24, reduceMotion: true), 0)
        XCTAssertEqual(IMessageTypingIndicatorBubble.dotOpacity(dotIndex: 0, timeSeconds: 0.24, reduceMotion: true), 0.45)

        // Entrance motion tokens degrade cleanly under Reduce Motion.
        XCTAssertEqual(IMessageMotionTokens.entranceOffset(isOutgoing: true, reduceMotion: true), .zero)
        XCTAssertEqual(IMessageMotionTokens.entranceOffset(isOutgoing: false, reduceMotion: true), .zero)
        XCTAssertEqual(IMessageMotionTokens.entranceScale(isOutgoing: true, reduceMotion: true), 1.0)
        XCTAssertEqual(IMessageMotionTokens.entranceScale(isOutgoing: false, reduceMotion: true), 1.0)
        XCTAssertNotEqual(IMessageMotionTokens.entranceOffset(isOutgoing: true, reduceMotion: false), .zero)
        XCTAssertLessThan(IMessageMotionTokens.entranceScale(isOutgoing: true, reduceMotion: false), 1.0)

        XCTAssertEqual(
            IMessageMotionTokens.messageEntranceAnimation(isOutgoing: true, reduceMotion: true),
            IMessageMotionTokens.reducedMotionFade
        )
        XCTAssertEqual(
            IMessageMotionTokens.stackCycleAnimation(reduceMotion: true),
            IMessageMotionTokens.reducedMotionFade
        )
        XCTAssertEqual(
            IMessageMotionTokens.stackModeToggleAnimation(reduceMotion: true),
            IMessageMotionTokens.reducedMotionFade
        )
        XCTAssertEqual(
            IMessageMotionTokens.scrollToBottomAnimation(reduceMotion: true),
            IMessageMotionTokens.reducedMotionFade
        )
    }

    func testPhotoStackCyclingAndModeToggleRemainIndependentOfDownloadGate() {
        var stack = IMessagePhotoStackState(count: 3, initialIndex: 0)
        let dummyURL = URL(fileURLWithPath: "/tmp/synthetic-ready.png")

        // While active image is downloading or failed, Quick Look open gate blocks opening,
        // while stack cycling and mode toggling stay fully responsive.
        XCTAssertFalse(MumboQuickLookOpenGate.evaluate(state: .idle).isAllowed)
        XCTAssertFalse(MumboQuickLookOpenGate.evaluate(state: .downloading).isAllowed)
        XCTAssertEqual(MumboQuickLookOpenGate.evaluate(state: .downloading), .blockedDownloading)
        XCTAssertEqual(
            MumboQuickLookOpenGate.evaluate(state: .failed("Request timed out")),
            .retryRequired("Request timed out")
        )
        XCTAssertEqual(
            MumboQuickLookOpenGate.evaluate(state: .ready(dummyURL)),
            .allowed(dummyURL)
        )

        stack.stepForward()
        XCTAssertEqual(stack.activeIndex, 1)
        XCTAssertEqual(stack.badgeText, "2 / 3")

        stack.toggleMode()
        XCTAssertEqual(stack.mode, .grid)
        stack.toggleMode()
        XCTAssertEqual(stack.mode, .stack)

        XCTAssertTrue(stack.applySwipe(translationWidth: -52))
        XCTAssertEqual(stack.activeIndex, 2)
    }

    func testWhoReadDeliveryCaptionsStackOverflowAndInspectorModel() {
        let now = Date(timeIntervalSince1970: 1_766_714_400)
        let chMsg = MumboChatMessage(
            clientMsgID: "c-10",
            serverMessageID: "srv-10",
            seq: 10,
            senderID: "me",
            senderName: "Me",
            channelID: "ch-1",
            body: "Shipped!",
            deliveryState: .sent,
            kind: .channel,
            sentAt: now
        )
        let cursors = [
            MumboReadCursor(identity: "alice", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:05:00Z", displayName: "Alice"),
            MumboReadCursor(identity: "bob", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:04:00Z", displayName: "Bob"),
            MumboReadCursor(identity: "carol", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:03:00Z", displayName: "Carol"),
            MumboReadCursor(identity: "dave", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:02:00Z", displayName: "Dave"),
            MumboReadCursor(identity: "eve", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:01:00Z", displayName: "Eve"),
            MumboReadCursor(identity: "frank", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T02:00:00Z", displayName: "Frank"),
            MumboReadCursor(identity: "grace", channelID: "ch-1", lastReadMessageID: "srv-10", lastReadSeq: 10, unreadCount: 0, updatedAt: "2026-12-26T01:59:00Z", displayName: "Grace")
        ]

        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(
                for: chMsg,
                isMine: true,
                latestSentOutgoingMessageID: chMsg.id,
                channelReadCursors: cursors,
                localIdentity: "me",
                latestReadOutgoingMessageID: chMsg.id,
                readerSummary: "Read by Alice, Bob +5"
            ),
            .readSummary(text: "Read by Alice, Bob +5", count: 7)
        )

        let dmMsg = MumboChatMessage(
            clientMsgID: "dm-10",
            serverMessageID: "dm-srv-10",
            seq: 10,
            senderID: "me",
            senderName: "Me",
            recipientID: "alice",
            channelID: "ch-1",
            body: "Hey Alice",
            deliveryState: .sent,
            kind: .directMessage,
            sentAt: now
        )
        let peerReceipt = MumboPeerReadReceipt(
            identity: "alice",
            lastReadMessageID: "dm-srv-10",
            lastReadSeq: 10,
            updatedAt: "2026-12-26T09:42:00Z",
            displayName: "Alice"
        )
        XCTAssertEqual(
            IMessageDeliveryCaption.resolve(
                for: dmMsg,
                isMine: true,
                latestSentOutgoingMessageID: dmMsg.id,
                directPeerReceipt: peerReceipt,
                localIdentity: "me",
                latestReadOutgoingMessageID: dmMsg.id,
                dmReadTimestamp: "09:42"
            ),
            .readAt(timeText: "09:42")
        )

        // Stack overflow math: max 5 visible avatars + overflow capsule
        let readers = MumboReadReceiptPolicy.readersForMessage(
            cursors: cursors,
            messageID: "srv-10",
            messageSeq: 10,
            excludingIdentity: "me"
        )
        let sliced7 = MumboReaderAvatarStackMetrics.slice(readers: readers)
        XCTAssertEqual(sliced7.visible.count, 5)
        XCTAssertEqual(sliced7.overflowCount, 2)
        let sliced4 = MumboReaderAvatarStackMetrics.slice(readers: Array(readers.prefix(4)))
        XCTAssertEqual(sliced4.visible.count, 4)
        XCTAssertEqual(sliced4.overflowCount, 0)

        // Reader Inspector empty / populated / unread-in-channel derivation
        let emptyModel = MumboReaderInspectorModel.build(
            for: chMsg,
            channelReadCursors: [],
            channelParticipants: [
                MumboParticipant(id: "me", displayName: "Me", channelID: "ch-1", isSelf: true),
                MumboParticipant(id: "zoe", displayName: "Zoe", channelID: "ch-1")
            ],
            localIdentity: "me"
        )
        XCTAssertTrue(emptyModel.isEmpty)
        XCTAssertEqual(emptyModel.unreadParticipants.map(\.identity), ["zoe"])

        let populatedModel = MumboReaderInspectorModel.build(
            for: chMsg,
            channelReadCursors: Array(cursors.prefix(2)),
            channelParticipants: [
                MumboParticipant(id: "me", displayName: "Me", channelID: "ch-1", isSelf: true),
                MumboParticipant(id: "alice", displayName: "Alice", channelID: "ch-1"),
                MumboParticipant(id: "bob", displayName: "Bob", channelID: "ch-1"),
                MumboParticipant(id: "zoe", displayName: "Zoe", channelID: "ch-1")
            ],
            localIdentity: "me"
        )
        XCTAssertEqual(populatedModel.readers.map(\.identity), ["alice", "bob"])
        XCTAssertEqual(populatedModel.unreadParticipants.map(\.identity), ["zoe"])

        let dmModel = MumboReaderInspectorModel.build(
            for: dmMsg,
            directPeerReceipt: peerReceipt,
            channelParticipants: [
                MumboParticipant(id: "zoe", displayName: "Zoe", channelID: "ch-1")
            ],
            localIdentity: "me"
        )
        XCTAssertTrue(dmModel.isDirectMessage)
        XCTAssertEqual(dmModel.readers.map(\.identity), ["alice"])
        XCTAssertTrue(dmModel.unreadParticipants.isEmpty)

        // Avatar initial helper
        XCTAssertEqual(MumboAvatarView.initialCharacter(from: "alice"), "A")
        XCTAssertEqual(MumboAvatarView.initialCharacter(from: "  ", fallback: "bob"), "B")
        XCTAssertEqual(MumboAvatarView.initialCharacter(from: "", fallback: ""), "?")
    }
}
