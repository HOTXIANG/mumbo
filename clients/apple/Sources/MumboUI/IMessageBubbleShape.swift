import MumboCore
import SwiftUI

// MARK: - Canonical iMessage Bubble Metrics & Motion Tokens

/// Canonical layout and animation constants for the Apple-benchmark iMessage chat UI.
/// Shared by `MessagesView`, `IMessagePhotoStackView`, offline unit tests, and
/// `docs/ui-reference/imessage-chat/README.md`.
public enum IMessageBubbleMetrics {
    /// Outer corner radius for standalone bubbles and non-grouped edges.
    /// Keeps compatibility with `MumboChatStyle.bubbleCornerRadius >= 16`.
    public static let outerCornerRadius: CGFloat = 18
    /// Tighter corner radius along the sender edge between consecutive grouped bubbles.
    public static let groupedCornerRadius: CGFloat = 5
    /// Horizontal reach of the curved bottom iMessage tail beyond the bubble body edge.
    public static let tailWidth: CGFloat = 7
    /// Vertical span of the curved bottom iMessage tail measured upward from the bottom edge.
    public static let tailHeight: CGFloat = 11
    /// Minimum silence gap (seconds) that triggers a centered iMessage time separator (`15 min`).
    public static let timestampGapInterval: TimeInterval = 900
    /// Maximum horizontal reveal distance when left-swiping the timeline to inspect timestamps.
    public static let swipeTimestampRevealMax: CGFloat = 56
    /// Typing indicator dot diameter.
    public static let typingDotDiameter: CGFloat = 6.5
    /// Spacing between adjacent typing indicator dots.
    public static let typingDotSpacing: CGFloat = 4
    /// Peak upward displacement (pt) of each oscillating typing dot.
    public static let typingDotWaveOffset: CGFloat = -3.5
    /// Phase stagger (seconds) between consecutive typing dots.
    public static let typingDotStaggerSeconds: TimeInterval = 0.16
    /// Full oscillation cycle duration (seconds) for the typing wave.
    public static let typingDotCycleDuration: TimeInterval = 0.96
    /// Floating glass scroll-to-bottom button diameter.
    public static let scrollToBottomButtonSize: CGFloat = 36
}

/// Canonical spring choreography tokens for iMessage bubbles, Photo Stacks, and scrolling.
public enum IMessageMotionTokens {
    public static let outgoingFlyIn = Animation.spring(
        response: 0.34,
        dampingFraction: 0.78,
        blendDuration: 0.08
    )
    public static let incomingPopIn = Animation.spring(
        response: 0.38,
        dampingFraction: 0.80,
        blendDuration: 0.08
    )
    public static let stackCycle = Animation.spring(
        response: 0.32,
        dampingFraction: 0.82
    )
    public static let stackModeToggle = Animation.spring(
        response: 0.36,
        dampingFraction: 0.84
    )
    public static let scrollToBottom = Animation.spring(
        response: 0.35,
        dampingFraction: 0.88
    )
    public static let swipeSnapBack = Animation.spring(
        response: 0.30,
        dampingFraction: 0.82
    )
    public static let reducedMotionFade = Animation.easeOut(duration: 0.15)

    /// Returns the entrance animation respecting `accessibilityReduceMotion`.
    public static func messageEntranceAnimation(
        isOutgoing: Bool,
        reduceMotion: Bool
    ) -> Animation {
        if reduceMotion { return reducedMotionFade }
        return isOutgoing ? outgoingFlyIn : incomingPopIn
    }

    /// Returns the initial spatial offset used for tactile message entrance animations.
    /// Zeroed when `reduceMotion` is enabled.
    public static func entranceOffset(
        isOutgoing: Bool,
        reduceMotion: Bool
    ) -> CGSize {
        if reduceMotion { return .zero }
        return isOutgoing
            ? CGSize(width: 14, height: 18)
            : CGSize(width: -10, height: 8)
    }

    /// Returns the initial scale factor used for message entrance animations.
    /// Fixed at `1.0` when `reduceMotion` is enabled.
    public static func entranceScale(
        isOutgoing: Bool,
        reduceMotion: Bool
    ) -> CGFloat {
        if reduceMotion { return 1.0 }
        return isOutgoing ? 0.92 : 0.94
    }

    public static func stackCycleAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionFade : stackCycle
    }

    public static func stackModeToggleAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionFade : stackModeToggle
    }

    public static func scrollToBottomAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionFade : scrollToBottom
    }

    public static func swipeSnapBackAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedMotionFade : swipeSnapBack
    }
}

// MARK: - Bubble Position Classifier, Radii & Side

/// Position of a message bubble inside a consecutive `MumboMessageGroup`.
public enum IMessageBubblePosition: String, Equatable, Sendable, CaseIterable {
    case single
    case first
    case middle
    case last

    /// Whether this group position normally carries a curved bottom tail.
    public var showsTail: Bool {
        self == .single || self == .last
    }

    /// Classifies an item at `index` inside a run of `count` consecutive messages.
    public static func classify(count: Int, index: Int) -> IMessageBubblePosition {
        guard count > 1 else { return .single }
        if index <= 0 { return .first }
        if index >= count - 1 { return .last }
        return .middle
    }

    /// Classifies every message inside a `MumboMessageGroup`.
    public static func classifyGroup(_ messages: [MumboChatMessage]) -> [IMessageBubblePosition] {
        let count = messages.count
        guard count > 0 else { return [] }
        return (0..<count).map { classify(count: count, index: $0) }
    }

    /// Suppresses the tail on a text bubble when an image attachment immediately follows
    /// inside the same message so the visual endpoint stays crisp on the bottom element.
    public static func effectiveShowsTail(
        position: IMessageBubblePosition,
        hasTrailingAttachments: Bool
    ) -> Bool {
        !hasTrailingAttachments && position.showsTail
    }
}

/// Logical horizontal side of a chat bubble (mirrors cleanly for RTL layouts).
public enum IMessageBubbleSide: String, Equatable, Sendable {
    case leading
    case trailing
}

/// Logical corner radii of a grouped iMessage bubble before RTL mirroring.
public struct IMessageCornerRadii: Equatable, Sendable {
    public let topLeading: CGFloat
    public let topTrailing: CGFloat
    public let bottomLeading: CGFloat
    public let bottomTrailing: CGFloat

    public init(
        topLeading: CGFloat,
        topTrailing: CGFloat,
        bottomLeading: CGFloat,
        bottomTrailing: CGFloat
    ) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }

    /// Returns uniform corner radii where all four corners share the exact same radius.
    public static func uniform(
        radius: CGFloat = IMessageBubbleMetrics.outerCornerRadius
    ) -> IMessageCornerRadii {
        IMessageCornerRadii(
            topLeading: radius,
            topTrailing: radius,
            bottomLeading: radius,
            bottomTrailing: radius
        )
    }

    /// Resolves logical corner radii for a bubble.
    /// In the Apple-First v2 benchmark, all four corners share identical `outerRadius`
    /// (`18pt` default) across `.single`, `.first`, `.middle`, and `.last` on both sides.
    public static func resolve(
        position: IMessageBubblePosition,
        side: IMessageBubbleSide,
        outerRadius: CGFloat = IMessageBubbleMetrics.outerCornerRadius,
        groupedRadius: CGFloat = IMessageBubbleMetrics.groupedCornerRadius
    ) -> IMessageCornerRadii {
        _ = position
        _ = side
        _ = groupedRadius
        return uniform(radius: outerRadius)
    }
}

// MARK: - Curved iMessage Bubble Shape (Insettable & RTL-Aware)

/// Continuous rounded-corner iMessage bubble with an optional smooth Bézier bottom tail.
/// The tail extends outward by `IMessageBubbleMetrics.tailWidth` beyond the body rect so
/// message content keeps symmetric inner padding regardless of group position.
public struct IMessageBubbleShape: InsettableShape, Equatable, Sendable {
    public let position: IMessageBubblePosition
    public let side: IMessageBubbleSide
    public let showsTail: Bool
    public let isRightToLeft: Bool
    public let outerCornerRadius: CGFloat
    public let groupedCornerRadius: CGFloat
    public let tailWidth: CGFloat
    public let tailHeight: CGFloat
    public var insetAmount: CGFloat

    public init(
        position: IMessageBubblePosition = .single,
        side: IMessageBubbleSide = .trailing,
        showsTail: Bool? = nil,
        layoutDirection: LayoutDirection = .leftToRight,
        outerCornerRadius: CGFloat = IMessageBubbleMetrics.outerCornerRadius,
        groupedCornerRadius: CGFloat = IMessageBubbleMetrics.groupedCornerRadius,
        tailWidth: CGFloat = IMessageBubbleMetrics.tailWidth,
        tailHeight: CGFloat = IMessageBubbleMetrics.tailHeight,
        insetAmount: CGFloat = 0
    ) {
        self.position = position
        self.side = side
        self.showsTail = showsTail ?? position.showsTail
        self.isRightToLeft = (layoutDirection == .rightToLeft)
        self.outerCornerRadius = outerCornerRadius
        self.groupedCornerRadius = groupedCornerRadius
        self.tailWidth = tailWidth
        self.tailHeight = tailHeight
        self.insetAmount = insetAmount
    }

    public func inset(by amount: CGFloat) -> IMessageBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    /// Physical right-side tail placement after applying RTL mirroring.
    public var placesTailOnPhysicalRight: Bool {
        switch (side, isRightToLeft) {
        case (.trailing, false), (.leading, true):
            return true
        case (.leading, false), (.trailing, true):
            return false
        }
    }

    public func path(in rect: CGRect) -> Path {
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard insetRect.origin.x.isFinite,
              insetRect.origin.y.isFinite,
              insetRect.size.width.isFinite,
              insetRect.size.height.isFinite,
              insetRect.size.width > 1,
              insetRect.size.height > 1 else {
            return Path()
        }

        let radii = IMessageCornerRadii.resolve(
            position: position,
            side: side,
            outerRadius: max(0, outerCornerRadius - insetAmount),
            groupedRadius: max(0, groupedCornerRadius - insetAmount)
        )

        // Build geometry assuming the inner/tail edge sits on the physical right side,
        // then mirror horizontally when the physical tail side is left.
        let rightEdgePath = buildRightAlignedPath(
            in: insetRect,
            topOuterRadius: radii.topLeading,
            topInnerRadius: radii.topTrailing,
            bottomOuterRadius: radii.bottomLeading,
            bottomInnerRadius: radii.bottomTrailing,
            includeTail: showsTail
        )

        if placesTailOnPhysicalRight {
            return rightEdgePath
        } else {
            let mirror = CGAffineTransform(translationX: insetRect.minX + insetRect.maxX, y: 0)
                .scaledBy(x: -1, y: 1)
            return rightEdgePath.applying(mirror)
        }
    }

    private func buildRightAlignedPath(
        in rect: CGRect,
        topOuterRadius: CGFloat,
        topInnerRadius: CGFloat,
        bottomOuterRadius: CGFloat,
        bottomInnerRadius: CGFloat,
        includeTail: Bool
    ) -> Path {
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY
        let maxRadius = min(rect.width * 0.5, rect.height * 0.5)

        let tl = min(max(0, topOuterRadius), maxRadius)
        let tr = min(max(0, topInnerRadius), maxRadius)
        let bl = min(max(0, bottomOuterRadius), maxRadius)
        let br = min(max(0, bottomInnerRadius), maxRadius)

        // When no tail is rendered and all four corners match, delegate directly to SwiftUI's
        // native continuous superellipse (squircle) rounded rectangle path.
        if !includeTail && tl == tr && tr == bl && bl == br {
            return Path(roundedRect: rect, cornerRadius: tl, style: .continuous)
        }

        // Compute Apple continuous-corner reach factor (1.0 -> 1.5286649466) smoothly per corner
        // based on the available straight-edge half-spans so short single-line pills never overlap.
        let topHalfW = rect.width * 0.5
        let sideHalfH = rect.height * 0.5
        let effTailW = includeTail ? max(0, tailWidth) : 0
        let effTailH = includeTail ? min(max(6, tailHeight), max(6, rect.height - tr - 2)) : 0

        let tlT = Self.continuousBlendFactor(radius: tl, availIn: sideHalfH, availOut: topHalfW)
        let trAvailOut = includeTail ? max(tr, rect.height - effTailH - 1) : sideHalfH
        let trT = Self.continuousBlendFactor(radius: tr, availIn: topHalfW, availOut: trAvailOut)
        let blT = Self.continuousBlendFactor(radius: bl, availIn: topHalfW, availOut: sideHalfH)
        let brT = Self.continuousBlendFactor(radius: br, availIn: sideHalfH, availOut: topHalfW)

        let tlReach = tl * Self.continuousReach(for: tlT)
        let trReach = tr * Self.continuousReach(for: trT)
        let blReach = bl * Self.continuousReach(for: blT)
        let brReach = br * Self.continuousReach(for: brT)

        var p = Path()

        // Start after top-left continuous corner along top edge.
        p.move(to: CGPoint(x: minX + tlReach, y: minY))
        p.addLine(to: CGPoint(x: maxX - trReach, y: minY))

        // Top-right corner (inner top).
        if tr > 0 {
            Self.addContinuousCorner(
                to: &p,
                vertex: CGPoint(x: maxX, y: minY),
                inDir: CGPoint(x: -1, y: 0),
                outDir: CGPoint(x: 0, y: 1),
                radius: tr,
                blend: trT
            )
        }

        if includeTail {
            let tailStartY = max(minY + trReach, maxY - effTailH)
            let bottomJoinX = max(minX + blReach, maxX - max(brReach, effTailW + 7))

            // Straight right edge down to the start of the tail flare.
            p.addLine(to: CGPoint(x: maxX, y: tailStartY))

            // Outer tail curve sweeping down and outward to the rounded bottom-right tip.
            p.addCurve(
                to: CGPoint(x: maxX + effTailW, y: maxY - 0.5),
                control1: CGPoint(x: maxX, y: maxY - effTailH * 0.42),
                control2: CGPoint(x: maxX + effTailW * 0.48, y: maxY - effTailH * 0.14)
            )

            // Tip cap returning inward and smooth concave sweep onto the flat bottom edge.
            p.addCurve(
                to: CGPoint(x: maxX - 1.6, y: maxY - 2.6),
                control1: CGPoint(x: maxX + effTailW * 0.48, y: maxY + 0.35),
                control2: CGPoint(x: maxX + effTailW * 0.04, y: maxY - 0.85)
            )
            p.addCurve(
                to: CGPoint(x: bottomJoinX, y: maxY),
                control1: CGPoint(x: maxX - 4.2, y: maxY - 0.15),
                control2: CGPoint(x: bottomJoinX + (maxX - bottomJoinX) * 0.45, y: maxY)
            )
        } else {
            // Right edge down to bottom-right continuous corner.
            p.addLine(to: CGPoint(x: maxX, y: maxY - brReach))

            // Bottom-right corner (inner bottom).
            if br > 0 {
                Self.addContinuousCorner(
                    to: &p,
                    vertex: CGPoint(x: maxX, y: maxY),
                    inDir: CGPoint(x: 0, y: -1),
                    outDir: CGPoint(x: -1, y: 0),
                    radius: br,
                    blend: brT
                )
            }
        }

        // Bottom edge to bottom-left continuous corner.
        p.addLine(to: CGPoint(x: minX + blReach, y: maxY))

        // Bottom-left corner (outer bottom).
        if bl > 0 {
            Self.addContinuousCorner(
                to: &p,
                vertex: CGPoint(x: minX, y: maxY),
                inDir: CGPoint(x: 1, y: 0),
                outDir: CGPoint(x: 0, y: -1),
                radius: bl,
                blend: blT
            )
        }

        // Left edge back to top-left continuous corner.
        p.addLine(to: CGPoint(x: minX, y: minY + tlReach))

        // Top-left corner (outer top).
        if tl > 0 {
            Self.addContinuousCorner(
                to: &p,
                vertex: CGPoint(x: minX, y: minY),
                inDir: CGPoint(x: 0, y: 1),
                outDir: CGPoint(x: 1, y: 0),
                radius: tl,
                blend: tlT
            )
        }

        p.closeSubpath()
        return p
    }

    /// Apple's canonical continuous-corner reach ratio (`1.5286649466 * r` when room permits).
    private static let continuousCornerMaxReach: CGFloat = 1.5286649466

    private static func continuousBlendFactor(
        radius: CGFloat,
        availIn: CGFloat,
        availOut: CGFloat
    ) -> CGFloat {
        guard radius > 0 else { return 0 }
        let ratio = min(availIn, availOut) / radius
        return min(1, max(0, (ratio - 1.0) / (continuousCornerMaxReach - 1.0)))
    }

    private static func continuousReach(for blend: CGFloat) -> CGFloat {
        1.0 + (continuousCornerMaxReach - 1.0) * blend
    }

    /// Appends Apple's exact 3-segment continuous superellipse (squircle) corner matching
    /// `Path(roundedRect:cornerRadius:style:.continuous)`, smoothly blending toward a 3-segment
    /// circular corner as straight-edge space tightens toward `radius`.
    private static func addContinuousCorner(
        to path: inout Path,
        vertex: CGPoint,
        inDir: CGPoint,
        outDir: CGPoint,
        radius r: CGFloat,
        blend t: CGFloat
    ) {
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(
                x: vertex.x + (inDir.x * u + outDir.x * v) * r,
                y: vertex.y + (inDir.y * u + outDir.y * v) * r
            )
        }

        // Normalized 3-segment cubic Bézier points in local (u = incoming edge, v = outgoing edge):
        //   t = 0: 3-segment circular arc (reach = 1.0 * r)
        //   t = 1: Apple continuous rounded-rect superellipse (reach = 1.5286649466 * r)
        let c1 = pt(lerp(0.8734, 1.0884900093), 0)
        let c2 = pt(lerp(0.7479, 0.8684070110), lerp(0.0241, 0))
        let p1 = pt(lerp(0.6303, 0.6314939857), lerp(0.0709, 0.0749114007))

        let c3 = pt(lerp(0.3750, 0.3728240132), lerp(0.1725, 0.1690600067))
        let c4 = pt(lerp(0.1725, 0.1690600067), lerp(0.3750, 0.3728240132))
        let p2 = pt(lerp(0.0709, 0.0749114007), lerp(0.6303, 0.6314939857))

        let c5 = pt(lerp(0.0241, 0), lerp(0.7479, 0.8684070110))
        let c6 = pt(0, lerp(0.8734, 1.0884900093))
        let p3 = pt(0, lerp(1.0, continuousCornerMaxReach))

        path.addCurve(to: p1, control1: c1, control2: c2)
        path.addCurve(to: p2, control1: c3, control2: c4)
        path.addCurve(to: p3, control1: c5, control2: c6)
    }
}

// MARK: - Centered Time Separator & Delivery Status Helpers

/// Pure helpers for centered iMessage time separators and per-message hover/swipe timestamps.
public enum IMessageTimeSeparatorHelper {
    public static func shouldShowSeparator(
        previousDate: Date?,
        currentDate: Date,
        gapInterval: TimeInterval = IMessageBubbleMetrics.timestampGapInterval,
        calendar: Calendar = .current
    ) -> Bool {
        guard let previousDate else { return true }
        if !calendar.isDate(previousDate, inSameDayAs: currentDate) {
            return true
        }
        return abs(currentDate.timeIntervalSince(previousDate)) >= gapInterval
    }

    public static func formattedSeparatorLabel(
        for date: Date,
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.timeStyle = .short
        timeFormatter.dateStyle = .none
        let timeString = timeFormatter.string(from: date)

        if calendar.isDate(date, inSameDayAs: referenceDate) {
            return "Today \(timeString)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: referenceDate),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(timeString)"
        }
        let startOfRef = calendar.startOfDay(for: referenceDate)
        let startOfDate = calendar.startOfDay(for: date)
        if let days = calendar.dateComponents([.day], from: startOfDate, to: startOfRef).day,
           days > 0 && days < 7 {
            let weekdayFormatter = DateFormatter()
            weekdayFormatter.locale = locale
            weekdayFormatter.dateFormat = "EEEE"
            return "\(weekdayFormatter.string(from: date)) \(timeString)"
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.dateFormat = "MMM d"
        return "\(dateFormatter.string(from: date)), \(timeString)"
    }

    public static func formattedHoverTimestamp(
        for date: Date,
        locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}

/// Lightweight delivery & read-receipt status subtitle for outgoing messages.
public enum IMessageDeliveryCaption: Equatable, Sendable {
    case none
    case sending
    case delivered
    case read
    case readAt(timeText: String)
    case readBy(count: Int)
    case readSummary(text: String, count: Int)
    case failed(reason: String)

    public static func resolve(
        for message: MumboChatMessage,
        isMine: Bool,
        latestSentOutgoingMessageID: UUID?,
        directPeerReceipt: MumboPeerReadReceipt? = nil,
        channelReadCursors: [MumboReadCursor] = [],
        localIdentity: String? = nil,
        latestReadOutgoingMessageID: UUID? = nil,
        readerSummary: String? = nil,
        dmReadTimestamp: String? = nil
    ) -> IMessageDeliveryCaption {
        switch message.deliveryState {
        case .sending:
            return .sending
        case .failed:
            return .failed(reason: message.failureReason ?? "Not sent")
        case .sent:
            guard isMine else { return .none }
            if let serverMsgID = message.serverMessageID, !serverMsgID.isEmpty {
                if message.kind == .directMessage {
                    if MumboReadReceiptPolicy.isMessageReadByPeer(
                        receipt: directPeerReceipt,
                        messageID: serverMsgID,
                        messageSeq: message.seq
                    ) {
                        if latestReadOutgoingMessageID == nil || message.id == latestReadOutgoingMessageID {
                            if let ts = dmReadTimestamp?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !ts.isEmpty {
                                return .readAt(timeText: ts)
                            }
                            return .read
                        }
                        return .none
                    }
                } else {
                    let count = MumboReadReceiptPolicy.channelReaderCount(
                        cursors: channelReadCursors,
                        messageID: serverMsgID,
                        messageSeq: message.seq,
                        excludingIdentity: localIdentity ?? message.senderID
                    )
                    if count > 0 {
                        if latestReadOutgoingMessageID == nil || message.id == latestReadOutgoingMessageID {
                            if let summary = readerSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !summary.isEmpty {
                                return .readSummary(text: summary, count: count)
                            }
                            return .readBy(count: count)
                        }
                        return .none
                    }
                }
            }
            if let latestSentOutgoingMessageID, message.id == latestSentOutgoingMessageID {
                return .delivered
            }
            return .none
        }
    }
}

// MARK: - 3-Dot Wave Typing Indicator Capsule

/// Design tokens for the who-is-typing indicator bubble (overlapping mini-avatars,
/// 3-dot wave, and localized caption).
public enum MumboTypingIndicatorUIStyle {
    public static let miniAvatarSize: CGFloat = 18
    public static let miniAvatarOverlap: CGFloat = -4
    public static let miniAvatarRingWidth: CGFloat = 1.5
    public static let maxVisibleMiniAvatars: Int = 3
    public static let contentSpacing: CGFloat = 6
}

/// Reusable Liquid Glass incoming-tail typing indicator bubble.
/// Shows up to `3` overlapping `18pt` circular mini-avatars (`-4pt` overlap, `1.5pt`
/// background-matching ring), a 3-dot oscillating wave (degrading to calm static dots
/// under `reduceMotion`), and a localized who-is-typing caption.
public struct IMessageTypingIndicatorBubble: View {
    public struct AvatarSlice: Equatable, Sendable {
        public let visible: [TypingParticipant]
        public let overflowCount: Int

        public init(visible: [TypingParticipant], overflowCount: Int) {
            self.visible = visible
            self.overflowCount = overflowCount
        }
    }

    public let participants: [String]
    public let typingParticipants: [TypingParticipant]
    public let ringColor: Color
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let locale: Locale
    public let loadAvatar: ((String, String?) async throws -> Data?)?
    /// Optional frozen animation timestamp (seconds) for deterministic snapshot rendering.
    public let staticPhaseSeconds: TimeInterval?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Backward-compatible legacy initializer accepting display names only.
    public init(
        participants: [String],
        staticPhaseSeconds: TimeInterval? = nil
    ) {
        self.participants = participants
        self.typingParticipants = []
        self.ringColor = .secondarySystemBackground
        self.serverKey = ""
        self.localIdentity = ""
        self.sessionScopeGeneration = 0
        self.avatarVersionsByID = [:]
        self.locale = .current
        self.loadAvatar = nil
        self.staticPhaseSeconds = staticPhaseSeconds
    }

    /// Rich initializer displaying overlapping mini-avatars, 3-dot wave, and localized caption.
    public init(
        typingParticipants: [TypingParticipant],
        ringColor: Color = .secondarySystemBackground,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        locale: Locale = .current,
        loadAvatar: ((String, String?) async throws -> Data?)? = nil,
        staticPhaseSeconds: TimeInterval? = nil
    ) {
        self.participants = typingParticipants.map {
            let trimmed = $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? $0.identity : trimmed
        }
        self.typingParticipants = typingParticipants
        self.ringColor = ringColor
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.locale = locale
        self.loadAvatar = loadAvatar
        self.staticPhaseSeconds = staticPhaseSeconds
    }

    /// Bounds visible mini-avatars to `maxVisible` (default `3`) and computes overflow count.
    public static func sliceAvatars(
        for participants: [TypingParticipant],
        maxVisible: Int = MumboTypingIndicatorUIStyle.maxVisibleMiniAvatars
    ) -> AvatarSlice {
        let cap = max(1, maxVisible)
        if participants.count <= cap {
            return AvatarSlice(visible: participants, overflowCount: 0)
        }
        return AvatarSlice(
            visible: Array(participants.prefix(cap)),
            overflowCount: participants.count - cap
        )
    }

    private static func isChineseLocale(_ locale: Locale) -> Bool {
        locale.identifier.lowercased().hasPrefix("zh")
            || locale.language.languageCode?.identifier == "zh"
    }

    /// Formats a localized who-is-typing caption for rich `TypingParticipant` entries.
    /// - `zh-Hans`: `"Alice 正在输入…"` / `"Alice、Bob 正在输入…"` / `"Alice、Bob 等 4 人正在输入…"`
    /// - `en`: `"Alice is typing…"` / `"Alice and Bob are typing…"` / `"Alice, Bob, and 2 more are typing…"`
    public static func localizedCaption(
        for participants: [TypingParticipant],
        locale: Locale = .current
    ) -> String {
        let names = participants.compactMap { participant -> String? in
            let name = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
            let id = participant.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }
        return localizedCaption(forNames: names, locale: locale)
    }

    /// Formats a localized who-is-typing caption from raw display names.
    public static func localizedCaption(
        forNames names: [String],
        locale: Locale = .current
    ) -> String {
        let cleaned = names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        let isChinese = isChineseLocale(locale)
        switch cleaned.count {
        case 1:
            return isChinese
                ? "\(cleaned[0]) 正在输入…"
                : "\(cleaned[0]) is typing…"
        case 2:
            return isChinese
                ? "\(cleaned[0])、\(cleaned[1]) 正在输入…"
                : "\(cleaned[0]) and \(cleaned[1]) are typing…"
        default:
            if isChinese {
                return "\(cleaned[0])、\(cleaned[1]) 等 \(cleaned.count) 人正在输入…"
            }
            return "\(cleaned[0]), \(cleaned[1]), and \(cleaned.count - 2) more are typing…"
        }
    }

    /// Generates a concise VoiceOver announcement describing active typers.
    public static func accessibilitySummary(for participants: [String]) -> String {
        let cleaned = participants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        switch cleaned.count {
        case 1:
            return "\(cleaned[0]) typing"
        case 2:
            return "\(cleaned[0]) and \(cleaned[1]) typing"
        default:
            return "\(cleaned[0]), \(cleaned[1]), and \(cleaned.count - 2) more typing"
        }
    }

    /// Computes vertical wave offset for a dot index at elapsed time `t`.
    public static func dotOffset(
        dotIndex: Int,
        timeSeconds: TimeInterval,
        reduceMotion: Bool
    ) -> CGFloat {
        guard !reduceMotion else { return 0 }
        let phase = (timeSeconds - Double(dotIndex) * IMessageBubbleMetrics.typingDotStaggerSeconds)
            / IMessageBubbleMetrics.typingDotCycleDuration
        let angle = phase * 2.0 * .pi
        let wave = max(0, sin(angle))
        return CGFloat(wave) * IMessageBubbleMetrics.typingDotWaveOffset
    }

    /// Computes subtle opacity pulse for a dot index at elapsed time `t`.
    public static func dotOpacity(
        dotIndex: Int,
        timeSeconds: TimeInterval,
        reduceMotion: Bool
    ) -> Double {
        if reduceMotion { return 0.45 }
        let phase = (timeSeconds - Double(dotIndex) * IMessageBubbleMetrics.typingDotStaggerSeconds)
            / IMessageBubbleMetrics.typingDotCycleDuration
        let angle = phase * 2.0 * .pi
        let wave = max(0, sin(angle))
        return 0.36 + 0.54 * wave
    }

    private var effectiveAccessibilityLabel: String {
        if !typingParticipants.isEmpty {
            let localized = Self.localizedCaption(for: typingParticipants, locale: locale)
            if !localized.isEmpty { return localized }
        }
        return Self.accessibilitySummary(for: participants)
    }

    public var body: some View {
        let shape = IMessageBubbleShape(
            position: .single,
            side: .leading,
            showsTail: true,
            layoutDirection: layoutDirection
        )
        let richCaption = Self.localizedCaption(for: typingParticipants, locale: locale)
        let legacyCaption = Self.localizedCaption(forNames: participants, locale: locale)

        HStack(spacing: MumboTypingIndicatorUIStyle.contentSpacing) {
            if !typingParticipants.isEmpty {
                avatarStack
            }

            if reduceMotion {
                staticDots
            } else if let staticPhaseSeconds {
                dotsRow(at: staticPhaseSeconds)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    dotsRow(at: context.date.timeIntervalSinceReferenceDate)
                }
            }

            if !richCaption.isEmpty {
                Text(richCaption)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if reduceMotion {
                Text(legacyCaption.isEmpty ? (Self.isChineseLocale(locale) ? "正在输入…" : "Typing…") : legacyCaption)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .modifier(TypingBubbleSurfaceModifier(shape: shape, colorScheme: colorScheme))
        .padding(.leading, IMessageBubbleMetrics.tailWidth)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effectiveAccessibilityLabel)
    }

    private var avatarStack: some View {
        let sliced = Self.sliceAvatars(for: typingParticipants)
        return HStack(spacing: MumboTypingIndicatorUIStyle.miniAvatarOverlap) {
            ForEach(Array(sliced.visible.enumerated()), id: \.element.id) { index, participant in
                let avatarLoader: ((String, String?) async throws -> Data?)? =
                    (participant.hasAvatar == false) ? nil : loadAvatar
                let label = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                MumboAvatarView(
                    userID: participant.identity,
                    displayName: label.isEmpty ? participant.identity : label,
                    size: MumboTypingIndicatorUIStyle.miniAvatarSize,
                    serverKey: serverKey,
                    identity: localIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    versionKey: avatarVersionsByID[participant.identity] ?? participant.avatarETag,
                    usesInitialFallback: true,
                    loadAvatar: avatarLoader
                )
                .overlay {
                    Circle()
                        .strokeBorder(ringColor, lineWidth: MumboTypingIndicatorUIStyle.miniAvatarRingWidth)
                }
                .zIndex(Double(sliced.visible.count - index))
                .accessibilityHidden(true)
            }
        }
    }

    private var staticDots: some View {
        HStack(spacing: IMessageBubbleMetrics.typingDotSpacing) {
            ForEach(0..<3, id: \.self) { _ in
                Circle()
                    .fill(Color.primary.opacity(0.45))
                    .frame(
                        width: IMessageBubbleMetrics.typingDotDiameter,
                        height: IMessageBubbleMetrics.typingDotDiameter
                    )
            }
        }
    }

    private func dotsRow(at time: TimeInterval) -> some View {
        HStack(spacing: IMessageBubbleMetrics.typingDotSpacing) {
            ForEach(0..<3, id: \.self) { idx in
                Circle()
                    .fill(Color.primary)
                    .opacity(Self.dotOpacity(dotIndex: idx, timeSeconds: time, reduceMotion: false))
                    .frame(
                        width: IMessageBubbleMetrics.typingDotDiameter,
                        height: IMessageBubbleMetrics.typingDotDiameter
                    )
                    .offset(y: Self.dotOffset(dotIndex: idx, timeSeconds: time, reduceMotion: false))
            }
        }
    }
}

private struct TypingBubbleSurfaceModifier: ViewModifier {
    let shape: IMessageBubbleShape
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(
                    .regular.tint(colorScheme == .light ? Color.black.opacity(0.03) : Color.white.opacity(0.07)),
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        colorScheme == .light ? Color.black.opacity(0.07) : Color.white.opacity(0.12),
                        lineWidth: 1
                    )
                )
                .shadow(
                    color: colorScheme == .light ? Color.black.opacity(0.06) : .clear,
                    radius: 4,
                    y: 1
                )
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background {
                Rectangle()
                    .fill(.regularMaterial)
                    .overlay(colorScheme == .light ? Color.black.opacity(0.04) : Color.white.opacity(0.05))
                    .clipShape(shape)
            }
            .overlay(
                shape.strokeBorder(
                    colorScheme == .light ? Color.black.opacity(0.07) : Color.white.opacity(0.12),
                    lineWidth: 1
                )
            )
            .shadow(
                color: colorScheme == .light ? Color.black.opacity(0.06) : .clear,
                radius: 4,
                y: 1
            )
    }
}
