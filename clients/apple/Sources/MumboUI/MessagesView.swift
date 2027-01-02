import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import Photos
import PhotosUI
#endif
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Pure, offline-testable rules for the inline timestamp shown while a pointer rests on a row.
enum MessageHoverTimestampPolicy {
    static let dwellNanoseconds: UInt64 = 80_000_000
    static let hoveredBubbleWidthFraction: CGFloat = 0.90
    static let maxSwipeRevealProgress: CGFloat = 0.05

    /// The swipe-to-reveal timestamp wins, so the same time is never shown twice.
    static func showsTimestamp(isHoveringRow: Bool, swipeRevealProgress: CGFloat) -> Bool {
        isHoveringRow && swipeRevealProgress < maxSwipeRevealProgress
    }

    /// Clears active and/or pending hover state when a lazy row leaves the viewport so a
    /// dwell task cannot reveal a timestamp on a recycled or off-screen row.
    static func clearOnDisappear(
        hoveredID: UUID?,
        pendingID: UUID?,
        disappearingID: UUID
    ) -> (hoveredID: UUID?, pendingID: UUID?, cancelTask: Bool) {
        let cancelTask = (pendingID == disappearingID)
        return (
            hoveredID: hoveredID == disappearingID ? nil : hoveredID,
            pendingID: cancelTask ? nil : pendingID,
            cancelTask: cancelTask
        )
    }
}

#if os(iOS)
/// Caps the width proposed to a bubble without stretching short messages to that width,
/// which `.frame(maxWidth:)` would do.
private struct MaxWidthCapModifier: ViewModifier {
    let maxWidth: CGFloat?

    func body(content: Content) -> some View {
        MaxWidthCapLayout(maxWidth: maxWidth) { content }
    }
}

private struct MaxWidthCapLayout: Layout {
    let maxWidth: CGFloat?

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        guard let maxWidth else { return proposal }
        return ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
#endif

/// Design tokens and layout metrics for the NeoMumble rounded Liquid Glass chat UI.
/// Referenced by both `MessagesView` and offline unit tests / `docs/ui-reference/`.
public enum MumboChatStyle {
    public static let bubbleCornerRadius: CGFloat = 18
    public static let systemPillCornerRadius: CGFloat = 16
    public static let attachmentCornerRadius: CGFloat = 16
    public static let pendingAttachmentCornerRadius: CGFloat = 12
    public static let composerFieldCornerRadius: CGFloat = 18
    public static let composerOuterCornerRadius: CGFloat = 24
    public static let composerButtonSize: CGFloat = 36
    public static let timelineHorizontalPadding: CGFloat = 16
    public static let timelineVerticalPadding: CGFloat = 12
    public static let timelineGroupSpacing: CGFloat = 12
    public static let timelineMessageSpacing: CGFloat = 4
    public static let bubbleHorizontalPadding: CGFloat = 14
    public static let bubbleVerticalPadding: CGFloat = 9
    public static let headerHorizontalPadding: CGFloat = MumboChatHeaderMetrics.defaultTrailingPadding
    public static let headerVerticalPadding: CGFloat = 5
    public static let headerAvatarInset: CGFloat = MumboChatHeaderMetrics.defaultAvatarInset
    public static let headerDefaultHeight: CGFloat = MumboChatHeaderMetrics.defaultCapsuleHeight
    public static let composerHorizontalPadding: CGFloat = 14
    public static let composerVerticalPadding: CGFloat = 10
    public static let bottomLockThreshold: CGFloat = 24.0
    public static let scrollToBottomRevealThreshold: CGFloat = 120.0
    public static let autoFoldMessageWindow: Int = 50
    public static let autoFoldIdleDelaySeconds: TimeInterval = 15.0
    public static let imageMaxWidth: CGFloat = MumboImageAspectSizer.defaultMaxWidth
    public static let imageMaxHeight: CGFloat = MumboImageAspectSizer.defaultMaxHeight
    public static let pendingImageMaxWidth: CGFloat = MumboImageAspectSizer.pendingMaxWidth
    public static let pendingImageMaxHeight: CGFloat = MumboImageAspectSizer.pendingMaxHeight
    public static let oppositeBubbleMinSpacer: CGFloat = 48
    public static let composerPlusButtonSize: CGFloat = 36
    public static let composerEmbeddedSendButtonSize: CGFloat = 28
    public static let composerSendButtonInset: CGFloat = 4
    public static let singleEmojiFontSize: CGFloat = 56
    public static let multiEmojiFontSize: CGFloat = 40
    public static let emojiOnlyVerticalPadding: CGFloat = 2
}

/// Pure geometry helper guaranteeing the circular sender avatar is strictly concentric
/// with the outer `Capsule()` left semicircle at every Dynamic Type scale.
public enum MumboChatHeaderMetrics {
    public struct Metrics: Equatable, Sendable {
        public let capsuleHeight: CGFloat
        public let capsuleRadius: CGFloat
        public let avatarDiameter: CGFloat
        public let avatarRadius: CGFloat
        public let avatarInset: CGFloat
        public let avatarCenter: CGPoint
    }

    public static let defaultAvatarInset: CGFloat = 3.0
    public static let defaultCapsuleHeight: CGFloat = 30.0
    public static let defaultTrailingPadding: CGFloat = 12.0
    /// Sticky sender ID pills render borderless (zero extra `.strokeBorder` overlay on OS 26+ and fallback).
    public static let showsPillBorderStroke: Bool = false
    /// Sticky sender ID pills omit inline timestamps (covered by centered 15-minute separators and swipe timestamps).
    public static let showsPillTimestamp: Bool = false

    /// Computes exact concentric pill geometry:
    /// - Outer capsule height `H = max(contentHeight, 2 * p + 12)`
    /// - Outer capsule corner radius `R = H / 2`
    /// - Inner avatar diameter `D = H - 2 * p`
    /// - Inner avatar radius `r = R - p`
    /// - Inner avatar center `(R, R)` (exact center of outer capsule's left semicircle)
    public static func resolve(contentHeight: CGFloat, padding: CGFloat) -> Metrics {
        let p = max(0, padding)
        let h = max(contentHeight, (p * 2) + 12)
        let rOuter = h / 2
        let d = h - (2 * p)
        let rInner = rOuter - p
        return Metrics(
            capsuleHeight: h,
            capsuleRadius: rOuter,
            avatarDiameter: d,
            avatarRadius: rInner,
            avatarInset: p,
            avatarCenter: CGPoint(x: rOuter, y: rOuter)
        )
    }
}

/// Pure, unit-testable hysteresis policy governing visibility of the chat jump-to-bottom button
/// and bottom-lock state across macOS 15+ / iOS 18+ (`onScrollGeometryChange`) and
/// macOS 14 / iOS 17 (`BottomAnchorOffsetKey` fallback).
public enum MumboScrollBottomPolicy {
    public static let defaultShowThreshold: CGFloat = MumboChatStyle.scrollToBottomRevealThreshold
    public static let defaultHideThreshold: CGFloat = MumboChatStyle.bottomLockThreshold
    public static let defaultBottomLockThreshold: CGFloat = MumboChatStyle.bottomLockThreshold
    public static let defaultQuantizationQuantum: CGFloat = 1.0

    public struct State: Equatable, Sendable {
        public let showsJumpToBottom: Bool
        public let isLockedToBottom: Bool

        public init(showsJumpToBottom: Bool, isLockedToBottom: Bool) {
            self.showsJumpToBottom = showsJumpToBottom
            self.isLockedToBottom = isLockedToBottom
        }

        public static let atBottom = State(showsJumpToBottom: false, isLockedToBottom: true)
    }

    /// Quantizes a raw distance from bottom to whole points (`1 pt` by default) to avoid subpixel churn.
    public static func quantizedDistance(
        _ rawDistance: CGFloat,
        quantum: CGFloat = defaultQuantizationQuantum
    ) -> CGFloat {
        guard rawDistance.isFinite else { return 0 }
        let clamped = max(0, rawDistance)
        guard quantum.isFinite, quantum > 0 else { return clamped }
        let quantized = (clamped / quantum).rounded() * quantum
        return quantized == 0 ? 0 : quantized
    }

    /// Computes quantized distance from bottom from `ScrollGeometry` dimensions.
    /// Returns `0` when content fits within the usable viewport or has not yet laid out.
    public static func distanceFromBottom(
        contentHeight: CGFloat,
        visibleMaxY: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        quantum: CGFloat = defaultQuantizationQuantum
    ) -> CGFloat {
        guard contentHeight.isFinite,
              visibleMaxY.isFinite,
              containerHeight.isFinite,
              contentHeight > 0,
              containerHeight > 0 else {
            return 0
        }
        let safeTop = topInset.isFinite ? max(0, topInset) : 0
        let safeBottom = bottomInset.isFinite ? max(0, bottomInset) : 0
        let usableViewportHeight = max(0, containerHeight - safeTop - safeBottom)
        if usableViewportHeight > 0 && contentHeight <= usableViewportHeight + 1.0 {
            return 0
        }
        let raw = (contentHeight + safeBottom) - visibleMaxY
        return quantizedDistance(raw, quantum: quantum)
    }

    /// Evaluates jump-to-bottom button visibility and bottom-lock state with hysteresis.
    ///
    /// - Empty timelines or content shorter than the viewport always resolve to `.atBottom` (hidden).
    /// - `distanceFromBottom <= hideThreshold` hides immediately.
    /// - `distanceFromBottom > showThreshold` reveals the button.
    /// - Distances inside `(hideThreshold, showThreshold]` preserve `currentlyShowingButton`.
    public static func evaluate(
        distanceFromBottom: CGFloat,
        hasVisibleMessages: Bool,
        contentFitsInViewport: Bool = false,
        currentlyShowingButton: Bool,
        showThreshold: CGFloat = defaultShowThreshold,
        hideThreshold: CGFloat = defaultHideThreshold,
        bottomLockThreshold: CGFloat = defaultBottomLockThreshold
    ) -> State {
        guard hasVisibleMessages, !contentFitsInViewport else {
            return .atBottom
        }
        let safeDistance = distanceFromBottom.isFinite ? max(0, distanceFromBottom) : 0
        let isLocked = safeDistance <= bottomLockThreshold
        let showsButton: Bool
        if safeDistance <= hideThreshold {
            showsButton = false
        } else if safeDistance > showThreshold {
            showsButton = true
        } else {
            showsButton = currentlyShowingButton
        }
        return State(showsJumpToBottom: showsButton, isLockedToBottom: isLocked)
    }

    /// Canonical state applied immediately on a programmatic jump to bottom.
    public static func stateAfterProgrammaticJumpToBottom() -> State {
        .atBottom
    }
}

/// Pure, offline-testable layout policy for the Apple-First v2 iMessage composer.
public enum MumboComposerLayout {
    public enum PlusMenuItem: String, CaseIterable, Equatable, Sendable {
        case goLive
        case screenShare
        case whipStream
        case camera
        case sendImage
        case sendFile
        case streams
    }

    /// Canonical order of actions consolidated inside the single left `+` menu.
    public static let plusMenuItems: [PlusMenuItem] = PlusMenuItem.allCases

    /// Returns whether the embedded trailing `↑` send button inside the input capsule
    /// should be visible. Hidden when there is no trimmed draft text and no ready attachment.
    public static func showsEmbeddedSendButton(canSubmit: Bool) -> Bool {
        canSubmit
    }

    /// Smooth spring/fade transition animation for showing/hiding the embedded `↑` button.
    public static func sendButtonAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? IMessageMotionTokens.reducedMotionFade
            : .spring(response: 0.24, dampingFraction: 0.80)
    }

    public static func isSupportedRasterImageURL(_ url: URL) -> Bool {
        if MumboLivePhotoPairing.isLivePhotoBundleURL(url) {
            return true
        }
        guard MumboPasteInspector.isImageFileURL(url) else { return false }
        let ext = url.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return !type.conforms(to: .svg)
    }

    public static func partitionFileSelection(_ urls: [URL]) -> (supported: [URL], unsupported: [URL]) {
        let paired = MumboLivePhotoPairing.partitionSelections(urls)
        let pairedVideoSet = Set(paired.unpairedVideoURLs)
        var supported: [URL] = []
        var unsupported: [URL] = []
        for url in urls {
            if MumboLivePhotoPairing.isLivePhotoBundleURL(url) {
                supported.append(url)
            } else if MumboLivePhotoPairing.isCompanionVideoURL(url) {
                if pairedVideoSet.contains(url) {
                    unsupported.append(url)
                } else {
                    supported.append(url)
                }
            } else if isSupportedRasterImageURL(url) {
                supported.append(url)
            } else {
                unsupported.append(url)
            }
        }
        return (supported, unsupported)
    }

    public static var unsupportedFileNotice: String {
        String(localized: "Only image files are supported right now (PNG, JPEG, WebP, GIF, HEIC).")
    }

    /// Builds the localized read-receipt status label text.
    public static func readCaptionText(for caption: IMessageDeliveryCaption) -> String? {
        switch caption {
        case .read:
            return String(localized: "Read")
        case let .readAt(timeText):
            return String(localized: "Read · \(timeText)")
        case let .readBy(count):
            return String(localized: "Read by \(count)")
        case let .readSummary(text, _):
            return text
        case .delivered:
            return String(localized: "Delivered")
        case .sending:
            return String(localized: "Sending…")
        case let .failed(reason):
            return reason
        case .none:
            return nil
        }
    }

    /// Formats a localized compact inline reader summary for `MessagesView`,
    /// using idiomatic EN (`Read by Alice, Bob +2`) and ZH (`Alice、Bob 等 4 人已读`).
    public static func localizedReaderSummary(
        readers: [MumboMessageReader],
        locale: Locale = .current
    ) -> String {
        MumboReadReceiptPolicy.formatReaderSummary(readers: readers, locale: locale)
    }
}

/// Persistent control-plane + live LiveKit chat view with sender grouping, sticky headers,
/// 24pt bottom-lock auto-scroll, optimistic send / `Not sent` retry, cross-channel PM cards,
/// system-event pills, restricted Markdown + safe auto-links, aspect-ratio-preserving image
/// attachments, native Preview / Quick Look viewing, and NeoMumble rounded Liquid Glass styling.
public struct MessagesView: View {
    public struct DirectMessageTarget: Equatable, Sendable {
        public let identity: String
        public let displayName: String

        public init(identity: String, displayName: String) {
            self.identity = identity
            self.displayName = displayName
        }
    }

    public let channel: MumboChannel
    public let messages: [MumboChatMessage]
    public let isJoined: Bool
    public let localIdentity: String?
    public let socialPreferences: [String: ParticipantSocialPreference]
    public let hasMoreHistory: Bool
    public let isLoadingHistory: Bool
    public let attachmentsByID: [String: MumboAttachment]
    public let directMessageTarget: DirectMessageTarget?
    public let typingParticipants: [String]
    public let typingParticipantItems: [TypingParticipant]
    public let channelReadCursors: [MumboReadCursor]
    public let directPeerReceipt: MumboPeerReadReceipt?
    public let channelParticipants: [MumboParticipant]
    public let presenceParticipants: [PresenceParticipant]
    public let mentionCandidates: [MumboMentionCandidate]
    public let avatarServerKey: String
    public let avatarIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let prefetchCache: AttachmentPrefetchCache?
    public let participants: [MumboParticipant]
    public let userProfilesByID: [String: MumboUserProfile]
    public let canShareScreen: Bool
    public let canUseCamera: Bool
    public let isScreenShareEnabled: Bool
    public let isCameraEnabled: Bool
    public let isLiveActive: Bool
    public let streamCount: Int
    public let onLoadUserProfile: ((String) async throws -> MumboUserProfile)?
    public let onStartDirectMessageFromProfile: ((MumboParticipant) -> Void)?
    public let onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)?
    public let onOpenGoLive: (() -> Void)?
    public let onToggleScreenShare: (() -> Void)?
    public let onOpenWHIP: (() -> Void)?
    public let onToggleCamera: (() -> Void)?
    public let onOpenStreamsPanel: (() -> Void)?
    public let isWindowActive: Bool
    public let onMarkConversationRead: ((String, UInt64?) -> Void)?
    public let onBottomLockChanged: ((Bool) -> Void)?
    public let onComposerTypingChanged: ((Bool) -> Void)?
    public let onComposerDraftEdited: ((Bool) -> Void)?
    public let onClearDirectMessageTarget: (() -> Void)?
    public let onLoadMoreHistory: (() async -> Void)?
    public let onSendMessage: (String) async -> Bool
    public let onSendMessageWithAttachments: ((String, [String]) async -> Bool)?
    public let onSendMessageWithMentions: ((String, [String], [String], Bool) async -> Bool)?
    public let onSendDirectMessage: ((DirectMessageTarget, String, [String]) async -> Bool)?
    public let onSendDirectMessageWithMentions: ((DirectMessageTarget, String, [String], [String]) async -> Bool)?
    public let onStartDirectMessage: ((DirectMessageTarget) -> Void)?
    public let onRetryMessage: ((MumboChatMessage) async -> Bool)?
    public let onUploadImage: ((Data, String, String, String?) async throws -> MumboAttachment)?
    public let onUploadImageHDR: ((Data, String, String, String?, Bool) async throws -> MumboAttachment)?
    public let onUploadLivePhotoVideo: ((String, Data, String) async throws -> MumboAttachment)?
    public let onLoadAttachmentData: ((String, MumboAttachmentVariant) async throws -> Data)?
    public let onLoadLivePhotoVideo: ((String) async throws -> Data)?
    public let isVoiceCallActive: Bool
    public let isAudioOutputMuted: Bool
    public let isChannelE2EE: Bool
    public let retentionPolicy: MumboRetentionPolicy?
    public let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    public let onCleanupGalleryPreviews: (() -> Void)?
    public let canManageMessages: Bool
    public let onEditMessage: ((MumboChatMessage, String, [String], Bool) async -> Bool)?
    public let onDeleteMessage: ((MumboChatMessage) async -> Bool)?
    public let onToggleReaction: ((MumboChatMessage, String) async -> Bool)?
    public let onSendMessageWithReply: ((String, [String], [String], Bool, String?) async -> Bool)?
    public let onSendDirectMessageWithReply: ((DirectMessageTarget, String, [String], [String], String?) async -> Bool)?
    public let guestDirectMessagesAllowed: Bool?
    public let isSignedInAccount: Bool
    public let onOpenAccountAuth: (() -> Void)?

    @State private var draftText: String = ""
    @State private var isSending: Bool = false
    @State private var isLockedToBottom: Bool = true
    @State private var isLatestMessageVisible: Bool = true
    @State private var isScrolledUpFarEnough: Bool = false
    @State private var hasUnseenBelow: Bool = false
    @State private var unseenCount: Int = 0
    @State private var scrollViewportWidth: CGFloat = 0
    @State private var visibleWindowLimit: Int = MumboChatStyle.autoFoldMessageWindow
    @State private var autoFoldTask: Task<Void, Never>?
    @StateObject private var interactionStore = ChatTimelineInteractionStore()
    @State private var hoveredMessageID: UUID?
    @State private var hoverPendingMessageID: UUID?
    @State private var inspectedMessageID: UUID?
    @State private var hoverDelayTask: Task<Void, Never>?
    @State private var inspectedMentionParticipant: MumboParticipant?
    @State private var inspectedMentionMessageID: UUID?
    @State private var caretUTF16Offset: Int = 0
    @State private var pendingCaretUTF16Offset: Int?
    @State private var activeMentionQuery: MumboActiveMentionQuery?
    @State private var mentionSelectedIndex: Int = 0
    @State private var selectedMentionIdentities: [String] = []
    @State private var dismissedMentionToken: String?
    @State private var swipeRevealOffset: CGFloat = 0
    @State private var inspectingProfileGroupID: String?
    @State private var inspectingPinnedProfileGroupID: String?
    #if os(macOS)
    @State private var pinnedHeaderGroupID: String?
    @State private var pinnedHeaderRoundedOffset: CGFloat = 0
    #endif
    @State private var knownMessageIDs: Set<UUID> = []
    @State private var hasSeededInitialMessages: Bool = false
    @State private var attachmentQueue = MumboPendingAttachmentQueue()
    @State private var activeUploadTasks: [UUID: Task<Void, Never>] = [:]
    @State private var uploadNotice: String?
    @State private var showingFileImporter: Bool = false
    @State private var showingImageImporter: Bool = false
    #if os(iOS)
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingIOSPhotosPicker: Bool = false
    @State private var showingIOSCamera: Bool = false
    @State private var iosCameraTargetChannelID: String?
    @State private var quickLookSession: NativeQuickLookSession?
    @State private var quickLookState = MumboQuickLookStateMachine()
    @State private var openingAttachmentID: String?
    @StateObject private var previewExporterHolder = PreviewExporterHolder()
    #elseif os(macOS)
    @StateObject private var macQuickLookController: MacQuickLookPanelController
    @State private var isMacQuickLookOpen: Bool = false
    #endif
    @State private var previewNotice: String?
    @State private var fullscreenLivePhotoAttachment: MumboAttachment?
    @State private var isDropTargeted: Bool = false
    @State private var isComposerFocused: Bool = false
    @State private var suppressTypingOnNextDraftChange: Bool = false
    @State private var replyingToMessage: MumboChatMessage?
    @State private var editingMessage: MumboChatMessage?
    @State private var pendingDeleteMessage: MumboChatMessage?
    @State private var reactionPickerMessageID: UUID?
    @State private var highlightedMessageID: UUID?
    @State private var pendingScrollToMessageID: UUID?
    @State private var highlightClearTask: Task<Void, Never>?
    @StateObject private var quickLookFrameStore = MumboQuickLookFrameStore()
    @State private var timelineMemoizer = MumboMessageTimelineMemoizer()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @ScaledMetric(relativeTo: .callout) private var scaledHeaderAvatarInset: CGFloat = MumboChatHeaderMetrics.defaultAvatarInset
    @ScaledMetric(relativeTo: .callout) private var scaledHeaderCapsuleHeight: CGFloat = MumboChatHeaderMetrics.defaultCapsuleHeight

    private static let bottomAnchorID = "mumbo-chat-bottom-anchor"

    private var maxAttachmentNotice: String {
        "Maximum \(attachmentQueue.maxItems) attachments per message."
    }

    private var shouldShowGuestDirectMessageBanner: Bool {
        guard directMessageTarget != nil, !isSignedInAccount else { return false }
        if guestDirectMessagesAllowed == false {
            return true
        }
        return messages.contains {
            $0.kind == .directMessage
                && $0.deliveryState == .failed
                && $0.failureReason == MumboAccountAuthCopy.directMessageFailureReasonSignInRequired
        }
    }

    public init(
        channel: MumboChannel,
        messages: [MumboChatMessage],
        isJoined: Bool,
        localIdentity: String?,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        hasMoreHistory: Bool = false,
        isLoadingHistory: Bool = false,
        attachmentsByID: [String: MumboAttachment] = [:],
        directMessageTarget: DirectMessageTarget? = nil,
        typingParticipants: [String] = [],
        typingParticipantItems: [TypingParticipant] = [],
        channelReadCursors: [MumboReadCursor] = [],
        directPeerReceipt: MumboPeerReadReceipt? = nil,
        channelParticipants: [MumboParticipant] = [],
        presenceParticipants: [PresenceParticipant] = [],
        mentionCandidates: [MumboMentionCandidate] = [],
        avatarServerKey: String = "",
        avatarIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        prefetchCache: AttachmentPrefetchCache? = nil,
        participants: [MumboParticipant] = [],
        userProfilesByID: [String: MumboUserProfile] = [:],
        canShareScreen: Bool = false,
        canUseCamera: Bool = false,
        isScreenShareEnabled: Bool = false,
        isCameraEnabled: Bool = false,
        isLiveActive: Bool = false,
        streamCount: Int = 0,
        onLoadUserProfile: ((String) async throws -> MumboUserProfile)? = nil,
        onStartDirectMessageFromProfile: ((MumboParticipant) -> Void)? = nil,
        onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)? = nil,
        onOpenGoLive: (() -> Void)? = nil,
        onToggleScreenShare: (() -> Void)? = nil,
        onOpenWHIP: (() -> Void)? = nil,
        onToggleCamera: (() -> Void)? = nil,
        onOpenStreamsPanel: (() -> Void)? = nil,
        isWindowActive: Bool = true,
        onMarkConversationRead: ((String, UInt64?) -> Void)? = nil,
        onBottomLockChanged: ((Bool) -> Void)? = nil,
        onComposerTypingChanged: ((Bool) -> Void)? = nil,
        onComposerDraftEdited: ((Bool) -> Void)? = nil,
        onClearDirectMessageTarget: (() -> Void)? = nil,
        onLoadMoreHistory: (() async -> Void)? = nil,
        onSendMessage: @escaping (String) async -> Bool,
        onSendMessageWithAttachments: ((String, [String]) async -> Bool)? = nil,
        onSendMessageWithMentions: ((String, [String], [String], Bool) async -> Bool)? = nil,
        onSendDirectMessage: ((DirectMessageTarget, String, [String]) async -> Bool)? = nil,
        onSendDirectMessageWithMentions: ((DirectMessageTarget, String, [String], [String]) async -> Bool)? = nil,
        onStartDirectMessage: ((DirectMessageTarget) -> Void)? = nil,
        onRetryMessage: ((MumboChatMessage) async -> Bool)? = nil,
        onUploadImage: ((Data, String, String, String?) async throws -> MumboAttachment)? = nil,
        onUploadImageHDR: ((Data, String, String, String?, Bool) async throws -> MumboAttachment)? = nil,
        onUploadLivePhotoVideo: ((String, Data, String) async throws -> MumboAttachment)? = nil,
        onLoadAttachmentData: ((String, MumboAttachmentVariant) async throws -> Data)? = nil,
        onLoadLivePhotoVideo: ((String) async throws -> Data)? = nil,
        isVoiceCallActive: Bool = false,
        isAudioOutputMuted: Bool = false,
        isChannelE2EE: Bool = false,
        retentionPolicy: MumboRetentionPolicy? = nil,
        onLoadUserAvatar: ((String, String?) async throws -> Data?)? = nil,
        onCleanupGalleryPreviews: (() -> Void)? = nil,
        canManageMessages: Bool = false,
        onEditMessage: ((MumboChatMessage, String, [String], Bool) async -> Bool)? = nil,
        onDeleteMessage: ((MumboChatMessage) async -> Bool)? = nil,
        onToggleReaction: ((MumboChatMessage, String) async -> Bool)? = nil,
        onSendMessageWithReply: ((String, [String], [String], Bool, String?) async -> Bool)? = nil,
        onSendDirectMessageWithReply: ((DirectMessageTarget, String, [String], [String], String?) async -> Bool)? = nil,
        guestDirectMessagesAllowed: Bool? = nil,
        isSignedInAccount: Bool = false,
        onOpenAccountAuth: (() -> Void)? = nil
    ) {
        self.channel = channel
        self.messages = messages
        self.isJoined = isJoined
        self.localIdentity = localIdentity
        self.socialPreferences = socialPreferences
        self.hasMoreHistory = hasMoreHistory
        self.isLoadingHistory = isLoadingHistory
        self.attachmentsByID = attachmentsByID
        self.directMessageTarget = directMessageTarget
        self.typingParticipants = typingParticipants
        self.typingParticipantItems = typingParticipantItems
        self.channelReadCursors = channelReadCursors
        self.directPeerReceipt = directPeerReceipt
        self.channelParticipants = channelParticipants
        self.presenceParticipants = presenceParticipants
        self.mentionCandidates = mentionCandidates
        self.avatarServerKey = avatarServerKey
        self.avatarIdentity = avatarIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.prefetchCache = prefetchCache
        self.participants = participants
        self.userProfilesByID = userProfilesByID
        self.canShareScreen = canShareScreen
        self.canUseCamera = canUseCamera
        self.isScreenShareEnabled = isScreenShareEnabled
        self.isCameraEnabled = isCameraEnabled
        self.isLiveActive = isLiveActive
        self.streamCount = streamCount
        self.onLoadUserProfile = onLoadUserProfile
        self.onStartDirectMessageFromProfile = onStartDirectMessageFromProfile
        self.onResetUserBio = onResetUserBio
        self.onOpenGoLive = onOpenGoLive
        self.onToggleScreenShare = onToggleScreenShare
        self.onOpenWHIP = onOpenWHIP
        self.onToggleCamera = onToggleCamera
        self.onOpenStreamsPanel = onOpenStreamsPanel
        self.isWindowActive = isWindowActive
        self.onMarkConversationRead = onMarkConversationRead
        self.onBottomLockChanged = onBottomLockChanged
        self.onComposerTypingChanged = onComposerTypingChanged
        self.onComposerDraftEdited = onComposerDraftEdited
        self.onClearDirectMessageTarget = onClearDirectMessageTarget
        self.onLoadMoreHistory = onLoadMoreHistory
        self.onSendMessage = onSendMessage
        self.onSendMessageWithAttachments = onSendMessageWithAttachments
        self.onSendMessageWithMentions = onSendMessageWithMentions
        self.onSendDirectMessage = onSendDirectMessage
        self.onSendDirectMessageWithMentions = onSendDirectMessageWithMentions
        self.onStartDirectMessage = onStartDirectMessage
        self.onRetryMessage = onRetryMessage
        self.onUploadImage = onUploadImage
        self.onUploadImageHDR = onUploadImageHDR
        self.onUploadLivePhotoVideo = onUploadLivePhotoVideo
        self.onLoadAttachmentData = onLoadAttachmentData
        self.onLoadLivePhotoVideo = onLoadLivePhotoVideo
        self.isVoiceCallActive = isVoiceCallActive
        self.isAudioOutputMuted = isAudioOutputMuted
        self.isChannelE2EE = isChannelE2EE
        self.retentionPolicy = retentionPolicy
        self.onLoadUserAvatar = onLoadUserAvatar
        self.onCleanupGalleryPreviews = onCleanupGalleryPreviews
        self.canManageMessages = canManageMessages
        self.onEditMessage = onEditMessage
        self.onDeleteMessage = onDeleteMessage
        self.onToggleReaction = onToggleReaction
        self.onSendMessageWithReply = onSendMessageWithReply
        self.onSendDirectMessageWithReply = onSendDirectMessageWithReply
        self.guestDirectMessagesAllowed = guestDirectMessagesAllowed
        self.isSignedInAccount = isSignedInAccount
        self.onOpenAccountAuth = onOpenAccountAuth
        #if os(macOS)
        self._macQuickLookController = StateObject(
            wrappedValue: MacQuickLookPanelController(prefetchCache: prefetchCache)
        )
        #endif
    }

    private var filteredMessages: [MumboChatMessage] {
        messages.filter { message in
            if message.kind == .systemEvent || message.senderID == localIdentity {
                return true
            }
            return !(socialPreferences[message.senderID]?.isIgnored ?? false)
        }
    }

    private var foldedOlderCount: Int {
        max(0, filteredMessages.count - visibleWindowLimit)
    }

    private var visibleMessages: [MumboChatMessage] {
        let all = filteredMessages
        guard all.count > visibleWindowLimit else { return all }
        return Array(all.suffix(visibleWindowLimit))
    }

    private func scheduleAutoFoldIfNeeded() {
        autoFoldTask?.cancel()
        autoFoldTask = nil
        guard isLockedToBottom,
              !isQuickLookOpen,
              visibleWindowLimit > MumboChatStyle.autoFoldMessageWindow,
              filteredMessages.count > MumboChatStyle.autoFoldMessageWindow else {
            return
        }
        let delayNs = UInt64(MumboChatStyle.autoFoldIdleDelaySeconds * 1_000_000_000)
        autoFoldTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled,
                  isLockedToBottom,
                  !isQuickLookOpen else {
                return
            }
            visibleWindowLimit = MumboChatStyle.autoFoldMessageWindow
        }
    }

    private func cancelAutoFold() {
        autoFoldTask?.cancel()
        autoFoldTask = nil
    }

    private func applyScrollBottomPolicyState(_ state: MumboScrollBottomPolicy.State) {
        let nextLatestVisible = !state.showsJumpToBottom
        if nextLatestVisible != isLatestMessageVisible {
            isLatestMessageVisible = nextLatestVisible
        }
        if state.showsJumpToBottom != isScrolledUpFarEnough {
            isScrolledUpFarEnough = state.showsJumpToBottom
        }
        if state.isLockedToBottom != isLockedToBottom {
            isLockedToBottom = state.isLockedToBottom
            onBottomLockChanged?(state.isLockedToBottom)
            if state.isLockedToBottom {
                hasUnseenBelow = false
                unseenCount = 0
                reportLatestReadIfVisible()
                scheduleAutoFoldIfNeeded()
            } else {
                cancelAutoFold()
            }
        }
    }

    private func applyScrollBottomDistance(
        _ distance: CGFloat,
        contentFitsInViewport: Bool = false
    ) {
        let quantized = MumboScrollBottomPolicy.quantizedDistance(distance)
        interactionStore.lastScrollDistanceFromBottom = quantized
        if interactionStore.isProgrammaticBottomJumpActive {
            if quantized <= MumboScrollBottomPolicy.defaultHideThreshold
                || contentFitsInViewport
                || visibleMessages.isEmpty {
                interactionStore.clearProgrammaticBottomJump()
            } else if quantized > interactionStore.programmaticJumpLastDistance + 8.0 {
                interactionStore.clearProgrammaticBottomJump()
            } else {
                interactionStore.programmaticJumpLastDistance = quantized
                applyScrollBottomPolicyState(MumboScrollBottomPolicy.stateAfterProgrammaticJumpToBottom())
                return
            }
        }
        let next = MumboScrollBottomPolicy.evaluate(
            distanceFromBottom: quantized,
            hasVisibleMessages: !visibleMessages.isEmpty,
            contentFitsInViewport: contentFitsInViewport,
            currentlyShowingButton: !isLatestMessageVisible
        )
        applyScrollBottomPolicyState(next)
    }

    private func recomputeScrollVisibility() {
        if #available(macOS 15.0, iOS 18.0, *) {
            applyScrollBottomDistance(interactionStore.lastScrollDistanceFromBottom)
            return
        }
        guard !visibleMessages.isEmpty else {
            applyScrollBottomPolicyState(.atBottom)
            return
        }
        let visibleBottomY = interactionStore.composerTopY > 0
            ? interactionStore.composerTopY
            : max(0, interactionStore.scrollViewportHeight - interactionStore.scrollBottomSafeAreaInset)
        guard visibleBottomY > 0, interactionStore.lastBottomAnchorY > 0 else {
            applyScrollBottomPolicyState(.atBottom)
            return
        }
        let rawDistance = interactionStore.lastBottomAnchorY - visibleBottomY
        let contentFits = interactionStore.lastBottomAnchorY <= visibleBottomY + 1.0
        applyScrollBottomDistance(rawDistance, contentFitsInViewport: contentFits)
    }

    private var timelineAttachmentIDs: [String] {
        var ids: [String] = []
        var seen = Set<String>()
        for message in visibleMessages.reversed() {
            for attID in message.attachmentIDs where seen.insert(attID).inserted {
                ids.append(attID)
            }
        }
        return ids
    }

    private func triggerEagerOriginalPrefetch(for sourceMessages: [MumboChatMessage]) {
        guard let prefetchCache, let onLoadAttachmentData else { return }
        var ids: [String] = []
        var seen = Set<String>()
        for message in sourceMessages.reversed() {
            for attID in message.attachmentIDs where seen.insert(attID).inserted {
                ids.append(attID)
            }
        }
        guard !ids.isEmpty else { return }
        prefetchCache.enqueueEagerOriginalDownloads(
            attachmentIDs: ids,
            metadataByID: attachmentsByID,
            loadData: onLoadAttachmentData
        )
    }

    private var activeOpeningAttachmentID: String? {
        #if os(macOS)
        macQuickLookController.openingAttachmentID
        #else
        openingAttachmentID
        #endif
    }

    private var activePreviewNotice: String? {
        #if os(macOS)
        previewNotice ?? macQuickLookController.lastErrorMessage
        #else
        previewNotice
        #endif
    }

    private var isQuickLookOpen: Bool {
        #if os(macOS)
        isMacQuickLookOpen
        #else
        quickLookState.isOpen
        #endif
    }

    private var latestSentOutgoingMessageID: UUID? {
        visibleMessages.last(where: {
            $0.senderID == localIdentity && $0.kind != .systemEvent && $0.deliveryState == .sent
        })?.id
    }

    private var latestReadChannelOutgoingMessageID: UUID? {
        visibleMessages.last(where: { message in
            guard message.senderID == localIdentity,
                  message.kind != .systemEvent,
                  message.kind != .directMessage,
                  message.deliveryState == .sent,
                  let serverMsgID = message.serverMessageID,
                  !serverMsgID.isEmpty else {
                return false
            }
            return MumboReadReceiptPolicy.channelReaderCount(
                cursors: channelReadCursors,
                messageID: serverMsgID,
                messageSeq: message.seq,
                excludingIdentity: localIdentity ?? message.senderID
            ) > 0
        })?.id
    }

    private var latestReadDMOutgoingMessageID: UUID? {
        visibleMessages.last(where: { message in
            guard message.senderID == localIdentity,
                  message.kind == .directMessage,
                  message.deliveryState == .sent,
                  let serverMsgID = message.serverMessageID,
                  !serverMsgID.isEmpty else {
                return false
            }
            return MumboReadReceiptPolicy.isMessageReadByPeer(
                receipt: directPeerReceipt,
                messageID: serverMsgID,
                messageSeq: message.seq
            )
        })?.id
    }

    private var isConversationWindowActive: Bool {
        #if os(macOS)
        return isWindowActive
        #else
        return isWindowActive && scenePhase == .active
        #endif
    }

    private var latestReadableMessage: MumboChatMessage? {
        if let pmTarget = directMessageTarget {
            return MumboSessionStore.latestReadableMessage(in: visibleMessages.filter {
                $0.kind == .directMessage
                    && ($0.senderID == pmTarget.identity || $0.recipientID == pmTarget.identity)
            })
        } else {
            return MumboSessionStore.latestReadableMessage(in: visibleMessages.filter {
                $0.kind != .systemEvent && $0.kind != .directMessage
            })
        }
    }

    private var latestReadableServerMessageKey: MessagesLatestReadableMessageKey? {
        let conversationID: String
        if let pmTarget = directMessageTarget {
            conversationID = "dm:\(pmTarget.identity)"
        } else {
            conversationID = "ch:\(channel.id)"
        }
        guard let msg = latestReadableMessage,
              let serverID = msg.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !serverID.isEmpty else {
            return nil
        }
        return MessagesLatestReadableMessageKey(
            conversationID: conversationID,
            serverMessageID: serverID,
            seq: msg.seq
        )
    }

    private func reportLatestReadIfVisible() {
        guard isConversationWindowActive, isLockedToBottom else { return }
        guard let msg = latestReadableMessage,
              let serverID = msg.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !serverID.isEmpty else {
            return
        }
        onMarkConversationRead?(serverID, msg.seq)
    }

    private var usesCompactReaderSheet: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var effectiveAvatarLocalIdentity: String {
        avatarIdentity.isEmpty ? (localIdentity ?? "") : avatarIdentity
    }

    private var hasActiveTypingIndicator: Bool {
        !typingParticipantItems.isEmpty || !typingParticipants.isEmpty
    }

    private func emitTypingChanged(_ isTyping: Bool) {
        if let onComposerTypingChanged {
            onComposerTypingChanged(isTyping)
        } else {
            onComposerDraftEdited?(isTyping)
        }
    }

    private func handleDraftTypingChange(_ newValue: String) {
        if suppressTypingOnNextDraftChange {
            suppressTypingOnNextDraftChange = false
            return
        }
        let hasText = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText && isJoined && isComposerFocused {
            emitTypingChanged(true)
        } else {
            emitTypingChanged(false)
        }
    }

    private var effectiveReaderLocale: Locale {
        if let preferred = Bundle.main.preferredLocalizations.first, !preferred.isEmpty {
            return Locale(identifier: preferred)
        }
        return .current
    }

    private func popoverInspectorBinding(for messageID: UUID) -> Binding<Bool> {
        Binding(
            get: { !usesCompactReaderSheet && inspectedMessageID == messageID },
            set: { isPresented in
                if !isPresented && inspectedMessageID == messageID {
                    inspectedMessageID = nil
                }
            }
        )
    }

    private var compactSheetMessageBinding: Binding<MumboChatMessage?> {
        Binding(
            get: {
                guard usesCompactReaderSheet, let id = inspectedMessageID else { return nil }
                return visibleMessages.first(where: { $0.id == id })
            },
            set: { next in
                if next == nil {
                    inspectedMessageID = nil
                }
            }
        )
    }

    private func makeInspectorModel(
        for message: MumboChatMessage,
        historySenderNames: [String: String]
    ) -> MumboReaderInspectorModel {
        MumboReaderInspectorModel.build(
            for: message,
            channelReadCursors: channelReadCursors,
            directPeerReceipt: directPeerReceipt,
            directPeerDisplayName: directMessageTarget?.displayName,
            channelParticipants: channelParticipants,
            presenceParticipants: presenceParticipants,
            localIdentity: localIdentity,
            socialPreferences: socialPreferences,
            historySenderNames: historySenderNames
        )
    }

    public var body: some View {
        let currentVisible = visibleMessages
        let memoSnapshot = timelineMemoizer.resolve(
            messages: currentVisible,
            cursors: channelReadCursors,
            excludingIdentity: localIdentity,
            socialPreferences: socialPreferences,
            presenceParticipants: presenceParticipants,
            channelParticipants: channelParticipants
        )
        let timeline = memoSnapshot.timeline
        let separatorIDs = memoSnapshot.separatorIDs
        let latestSentMineID = latestSentOutgoingMessageID
        let latestReadChannelMineID = latestReadChannelOutgoingMessageID
        let latestReadDMMineID = latestReadDMOutgoingMessageID
        let historySenderNames = memoSnapshot.historySenderNames
        let watermarksByMessageID = memoSnapshot.watermarksByMessageID
        let positionsByGroupID = memoSnapshot.positionsByGroupID
        let isDedicatedDM = (directMessageTarget != nil)

        MessagesBodyRootHost(
            hasDirectMessageHeader: directMessageTarget != nil,
            isDropTargeted: $isDropTargeted,
            onDropProviders: { providers in
                handleDroppedProviders(providers)
            },
            header: {
                if let pmTarget = directMessageTarget {
                    let isPeerOnline = presenceParticipants.contains { $0.identity == pmTarget.identity }
                        || channelParticipants.contains { $0.id == pmTarget.identity }
                    MumboDirectMessageHeaderView(
                        peerIdentity: pmTarget.identity,
                        displayName: pmTarget.displayName,
                        channelName: channel.name,
                        isOnline: isPeerOnline,
                        serverKey: avatarServerKey,
                        localIdentity: effectiveAvatarLocalIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        avatarVersionKey: avatarVersionsByID[pmTarget.identity],
                        onLoadAvatar: onLoadUserAvatar,
                        onBackToChannel: {
                            onClearDirectMessageTarget?()
                        }
                    )
                    Divider()
                }
            },
            scrollArea: {
                MessagesScrollContentHost(
                    scrollIdentity: "\(channel.id)|\(directMessageTarget?.identity ?? "")",
                    bottomAnchorID: Self.bottomAnchorID,
                    isTimelineEmpty: timeline.isEmpty,
                    hasVisibleMessages: !currentVisible.isEmpty,
                    interactionStore: interactionStore,
                    swipeRevealOffset: $swipeRevealOffset,
                    scrollViewportWidth: $scrollViewportWidth,
                    reduceMotion: reduceMotion,
                    stateConfig: MessagesScrollStateConfig(
                        timelineAttachmentIDs: timelineAttachmentIDs,
                        isWindowActive: isWindowActive,
                        scenePhase: scenePhase,
                        channelID: channel.id,
                        directPeerIdentity: directMessageTarget?.identity,
                        isJoined: isJoined,
                        latestReadableServerMessageKey: latestReadableServerMessageKey,
                        timelineIDs: timeline.map(\.id),
                        onAppear: {
                            if !hasSeededInitialMessages {
                                knownMessageIDs = Set(filteredMessages.map(\.id))
                                hasSeededInitialMessages = true
                            }
                            triggerEagerOriginalPrefetch(for: visibleMessages)
                            onBottomLockChanged?(isLockedToBottom)
                            reportLatestReadIfVisible()
                            scheduleAutoFoldIfNeeded()
                        },
                        onAttachmentIDsChanged: {
                            triggerEagerOriginalPrefetch(for: visibleMessages)
                        },
                        onActivityChanged: { active in
                            if active {
                                reportLatestReadIfVisible()
                            } else {
                                emitTypingChanged(false)
                            }
                        },
                        onConversationChanged: {
                            resetConversationUIState()
                        },
                        onJoinChanged: { wasJoined, nowJoined in
                            if !wasJoined && nowJoined {
                                reportLatestReadIfVisible()
                            } else if wasJoined && !nowJoined {
                                emitTypingChanged(false)
                            }
                        },
                        onLatestReadableChanged: {
                            reportLatestReadIfVisible()
                        },
                        onRecomputePinnedHeader: {
                            #if os(macOS)
                            recomputePinnedHeader(for: timeline)
                            #endif
                        }
                    ),
                    proxyConfig: MessagesScrollProxyConfig(
                        bottomAnchorID: Self.bottomAnchorID,
                        pendingScrollToMessageID: $pendingScrollToMessageID,
                        filteredMessagesCount: filteredMessages.count,
                        visibleWindowLimit: visibleWindowLimit,
                        hasActiveTypingIndicator: hasActiveTypingIndicator,
                        isLatestMessageVisible: isLatestMessageVisible,
                        isLockedToBottom: isLockedToBottom,
                        reduceMotion: reduceMotion,
                        onResolveNeededWindowLimit: { targetID in
                            guard let idx = filteredMessages.firstIndex(where: { $0.id == targetID }) else {
                                return nil
                            }
                            let needed = filteredMessages.count - idx + 2
                            return needed > visibleWindowLimit ? needed : nil
                        },
                        onSetVisibleWindowLimit: { nextLimit in
                            visibleWindowLimit = nextLimit
                        },
                        onHighlightMessage: { targetID in
                            triggerMessageHighlight(targetID)
                        },
                        onHandleMessageCountChange: { oldCount, newCount, proxy in
                            handleFilteredMessageCountChange(oldCount: oldCount, newCount: newCount, proxy: proxy)
                        },
                        onJumpToBottom: { proxy in
                            jumpToBottom(proxy: proxy)
                        },
                        onScrollDistanceFromBottomChanged: { distance in
                            applyScrollBottomDistance(distance)
                        },
                        onBottomAnchorChanged: { bottomMaxY in
                            if #unavailable(macOS 15.0, iOS 18.0) {
                                interactionStore.lastBottomAnchorY = bottomMaxY
                                recomputeScrollVisibility()
                            }
                        },
                        onComposerTopChanged: { topY in
                            if #unavailable(macOS 15.0, iOS 18.0), topY > 0 {
                                interactionStore.composerTopY = topY
                                recomputeScrollVisibility()
                            }
                        },
                        macStickyHeaders: {
                            #if os(macOS)
                            MessagesMacStickyHeaderConfig(
                                onStickyTopInsetChanged: { topInset in
                                    interactionStore.stickyHeaderTopInset = Double(topInset)
                                    recomputePinnedHeader(for: timeline)
                                },
                                onStickyHeaderHeightsChanged: { heights in
                                    interactionStore.stickyHeaderHeights = heights
                                    recomputePinnedHeader(for: timeline)
                                },
                                onStickyGroupFramesChanged: { frames in
                                    interactionStore.stickyGroupFrames = frames
                                    recomputePinnedHeader(for: timeline)
                                }
                            )
                            #else
                            nil
                            #endif
                        }()
                    ),
                    onDismissComposerFocus: {
                        dismissComposerFocus()
                    },
                    onRecomputeScrollVisibility: {
                        recomputeScrollVisibility()
                    },
                    timelineContent: {
                        timelineItemsContent(
                            timeline: timeline,
                            separatorIDs: separatorIDs,
                            positionsByGroupID: positionsByGroupID,
                            latestSentMineID: latestSentMineID,
                            latestReadChannelMineID: latestReadChannelMineID,
                            latestReadDMMineID: latestReadDMMineID,
                            historySenderNames: historySenderNames,
                            watermarksByMessageID: watermarksByMessageID,
                            isDedicatedDM: isDedicatedDM
                        )
                    },
                    pinnedHeaderContent: {
                        #if os(macOS)
                        MessagesMacPinnedHeaderOverlay(
                            activeGroupID: pinnedHeaderGroupID,
                            offsetY: pinnedHeaderRoundedOffset,
                            reduceMotion: reduceMotion
                        ) { activeGroupID in
                            if let activeGroup = timeline.compactMap({ item -> MumboMessageGroup? in
                                guard case let .group(group) = item, group.id == activeGroupID else { return nil }
                                return group
                            }).first {
                                let isMine = (activeGroup.senderID == localIdentity)
                                let isPM = (activeGroup.kind == .directMessage)
                                if isDedicatedDM ? !isMine : (!isMine || isPM) {
                                    stickyGroupHeader(activeGroup, isElevated: true, isPinnedOverlay: true)
                                        .padding(.horizontal, MumboChatStyle.timelineHorizontalPadding)
                                }
                            }
                        }
                        #endif
                    },
                    scrollToBottomButton: { action in
                        scrollToBottomButton(action: action)
                    },
                    composerContent: {
                        composerArea
                    }
                )
            }
        )
        .modifier(makeAttachmentPickersModifier())
        .modifier(makeOverlaySheetsModifier(historySenderNames: historySenderNames))
        .modifier(makeLifecycleModifier())
    }

    private func resetConversationUIState() {
        emitTypingChanged(false)
        inspectedMessageID = nil
        inspectedMentionParticipant = nil
        inspectedMentionMessageID = nil
        resetMentionAutocompleteState()
        clearMessageActionState()
        cancelAutoFold()
        hoverDelayTask?.cancel()
        hoverDelayTask = nil
        hoverPendingMessageID = nil
        hoveredMessageID = nil
        interactionStore.resetForConversationChange()
        visibleWindowLimit = MumboChatStyle.autoFoldMessageWindow
        inspectingProfileGroupID = nil
        #if os(macOS)
        pinnedHeaderGroupID = nil
        pinnedHeaderRoundedOffset = 0
        inspectingPinnedProfileGroupID = nil
        #endif
        isLockedToBottom = true
        hasUnseenBelow = false
        unseenCount = 0
        isScrolledUpFarEnough = false
        isLatestMessageVisible = true
        onBottomLockChanged?(true)
        reportLatestReadIfVisible()
    }

    private func triggerMessageHighlight(_ targetID: UUID) {
        withAnimation(MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion)) {
            highlightedMessageID = targetID
        }
        highlightClearTask?.cancel()
        let clearDelayNs = UInt64(MumboMessageActionsStyle.highlightDurationSeconds * 1_000_000_000)
        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: clearDelayNs)
            guard !Task.isCancelled else { return }
            if highlightedMessageID == targetID {
                withAnimation(MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion)) {
                    highlightedMessageID = nil
                }
            }
        }
    }

    private func handleFilteredMessageCountChange(oldCount: Int, newCount: Int, proxy: ScrollViewProxy) {
        guard let last = filteredMessages.last else {
            interactionStore.clearProgrammaticBottomJump()
            interactionStore.lastScrollDistanceFromBottom = 0
            applyScrollBottomPolicyState(.atBottom)
            return
        }
        let isMine = (last.senderID == localIdentity)
        let delta = newCount - oldCount
        if oldCount == 0 && newCount > 0 {
            if isLockedToBottom {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
                hasUnseenBelow = false
                unseenCount = 0
                isScrolledUpFarEnough = false
                isLatestMessageVisible = true
                reportLatestReadIfVisible()
                scheduleAutoFoldIfNeeded()
            }
        } else if delta > 0 && delta <= 5 {
            if isLockedToBottom || isMine {
                withAnimation(IMessageMotionTokens.scrollToBottomAnimation(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
                hasUnseenBelow = false
                unseenCount = 0
                isScrolledUpFarEnough = false
                isLatestMessageVisible = true
                reportLatestReadIfVisible()
                scheduleAutoFoldIfNeeded()
            } else {
                hasUnseenBelow = true
                unseenCount += delta
            }
        }
        let currentIDs = Set(filteredMessages.map(\.id))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            knownMessageIDs.formUnion(currentIDs)
        }
    }

    private func jumpToBottom(proxy: ScrollViewProxy) {
        hasUnseenBelow = false
        unseenCount = 0
        interactionStore.beginProgrammaticBottomJump(
            fromDistance: interactionStore.lastScrollDistanceFromBottom
        ) {
            applyScrollBottomDistance(interactionStore.lastScrollDistanceFromBottom)
        }
        let wasLocked = isLockedToBottom
        applyScrollBottomPolicyState(MumboScrollBottomPolicy.stateAfterProgrammaticJumpToBottom())
        if wasLocked {
            onBottomLockChanged?(true)
            reportLatestReadIfVisible()
            scheduleAutoFoldIfNeeded()
        }
        withAnimation(IMessageMotionTokens.scrollToBottomAnimation(reduceMotion: reduceMotion)) {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func makeAttachmentPickersModifier() -> MessagesAttachmentPickersModifier {
        MessagesAttachmentPickersModifier(
            showingImageImporter: $showingImageImporter,
            showingFileImporter: $showingFileImporter,
            imageAllowedContentTypes: Self.imageAndLivePhotoImporterTypes,
            onEnqueueImageURLs: { urls in
                enqueueFileURLs(urls)
            },
            onHandleSelectedFileURLs: { urls in
                handleSelectedFileURLs(urls)
            },
            iOSPhotoPicker: {
                #if os(iOS)
                MessagesIOSPhotoPickerConfig(
                    isPresented: $showingIOSPhotosPicker,
                    selection: $selectedPhotoItems,
                    maxSelectionCount: max(1, attachmentQueue.remainingCapacity),
                    onIngestItems: { items in
                        ingestPhotoPickerItems(items)
                    }
                )
                #else
                nil
                #endif
            }()
        )
    }

    private func makeOverlaySheetsModifier(historySenderNames: [String: String]) -> MessagesOverlaySheetsModifier {
        MessagesOverlaySheetsModifier(
            fullscreenLivePhotoAttachment: $fullscreenLivePhotoAttachment,
            pendingDeleteMessage: $pendingDeleteMessage,
            quickLookFrameStore: quickLookFrameStore,
            isVoiceCallActive: isVoiceCallActive,
            isAudioOutputMuted: isAudioOutputMuted,
            onLoadLivePhotoVideo: onLoadLivePhotoVideo,
            onDeleteMessage: onDeleteMessage,
            onDeleteFailure: {
                uploadNotice = String(localized: "Could not delete message. Please try again.")
            },
            iOSOverlays: {
                #if os(iOS)
                MessagesIOSOverlayConfig(
                    quickLookSession: $quickLookSession,
                    showingIOSCamera: $showingIOSCamera,
                    compactSheetMessage: compactSheetMessageBinding,
                    isChannelE2EE: (directMessageTarget == nil) && isChannelE2EE,
                    isDirectMessage: directMessageTarget != nil,
                    avatarServerKey: avatarServerKey,
                    effectiveAvatarLocalIdentity: effectiveAvatarLocalIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionsByID: avatarVersionsByID,
                    onLoadUserAvatar: onLoadUserAvatar,
                    onDismissQuickLook: { sessionID in
                        guard quickLookSession == nil || quickLookSession?.id == sessionID else { return }
                        quickLookSession = nil
                        cleanupIOSQuickLookSession()
                    },
                    onUseCameraPhoto: { payload in
                        let targetChannelID = iosCameraTargetChannelID
                        showingIOSCamera = false
                        iosCameraTargetChannelID = nil
                        guard let targetChannelID, channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(
                            data: payload.stillData,
                            filename: payload.filename,
                            liveVideoData: payload.liveVideoData,
                            liveVideoMIMEType: payload.liveVideoMIMEType
                        )
                    },
                    onCancelCamera: {
                        showingIOSCamera = false
                        iosCameraTargetChannelID = nil
                    },
                    makeInspectorModel: { targetMessage in
                        makeInspectorModel(for: targetMessage, historySenderNames: historySenderNames)
                    },
                    onCloseInspector: {
                        inspectedMessageID = nil
                    }
                )
                #else
                nil
                #endif
            }()
        )
    }

    private func makeLifecycleModifier() -> MessagesLifecycleModifier {
        MessagesLifecycleModifier(
            channelID: channel.id,
            sessionScopeGeneration: sessionScopeGeneration,
            onChannelIDChanged: { newChannelID in
                let removedIDs = attachmentQueue.scopeToChannel(newChannelID)
                for id in removedIDs {
                    activeUploadTasks[id]?.cancel()
                    activeUploadTasks.removeValue(forKey: id)
                }
                dismissQuickLookForChannelSwitch()
                #if os(iOS)
                showingIOSCamera = false
                iosCameraTargetChannelID = nil
                #endif
                uploadNotice = nil
                previewNotice = nil
                let channelMessages = visibleMessages.filter { $0.channelID == newChannelID }
                triggerEagerOriginalPrefetch(for: channelMessages)
            },
            onSessionScopeChanged: {
                timelineMemoizer.clearAll()
                clearMessageActionState()
            },
            onEscapePressed: {
                if reactionPickerMessageID != nil {
                    reactionPickerMessageID = nil
                    return .handled
                }
                if editingMessage != nil {
                    cancelEditing()
                    isComposerFocused = true
                    return .handled
                }
                if replyingToMessage != nil {
                    replyingToMessage = nil
                    return .handled
                }
                return .ignored
            },
            onDisappear: {
                emitTypingChanged(false)
                hoverDelayTask?.cancel()
                hoverDelayTask = nil
                hoverPendingMessageID = nil
                highlightClearTask?.cancel()
                highlightClearTask = nil
                hoveredMessageID = nil
                timelineMemoizer.clearAll()
                interactionStore.resetForConversationChange()
                #if os(iOS)
                // Presenting QuickLook full screen can trigger `onDisappear` on the underlying
                // view while QuickLook is still open; only clean up when no session is active.
                if quickLookSession == nil {
                    cleanupIOSQuickLookSession()
                }
                #else
                pinnedHeaderGroupID = nil
                pinnedHeaderRoundedOffset = 0
                inspectingPinnedProfileGroupID = nil
                macQuickLookController.dismiss()
                quickLookFrameStore.clearAll()
                onCleanupGalleryPreviews?()
                #endif
            },
            macLifecycle: {
                #if os(macOS)
                MessagesMacLifecycleConfig(
                    controller: macQuickLookController,
                    frameStore: quickLookFrameStore,
                    isComposerFocused: isComposerFocused,
                    onSpacebarOpen: { targetID in
                        openAttachmentByID(targetID)
                    },
                    onPasteProviders: { providers in
                        handlePasteProviders(providers)
                    },
                    onAppear: {
                        let cache = prefetchCache
                        macQuickLookController.prefetchCache = cache
                        macQuickLookController.isTargetOpenAllowed = { [weak cache] targetID in
                            guard let cache else { return true }
                            return MumboQuickLookOpenGate.evaluate(
                                state: cache.originalDownloadState(for: targetID)
                            ).isAllowed
                        }
                        macQuickLookController.onStateChanged = { open in
                            isMacQuickLookOpen = open
                        }
                    },
                    onPresentDebugQuickLook: { info in
                        #if DEBUG
                        guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1",
                              let attachmentID = info["attachmentID"] as? String,
                              let pngData = info["pngData"] as? Data else {
                            return
                        }
                        let width = info["width"] as? Int ?? 960
                        let height = info["height"] as? Int ?? 600
                        let metadata = MumboAttachment(
                            id: attachmentID,
                            mimeType: "image/png",
                            width: width,
                            height: height,
                            sizeBytes: Int64(pngData.count),
                            url: "/api/v1/attachments/\(attachmentID)",
                            thumbURL: "/api/v1/attachments/\(attachmentID)?variant=thumb",
                            createdAt: "2026-12-27T05:00:00Z"
                        )
                        macQuickLookController.present(
                            attachmentIDs: [attachmentID],
                            initialIndex: 0,
                            metadataByID: [attachmentID: metadata],
                            requireCachedOriginal: false,
                            loadData: { _, _ in pngData }
                        )
                        #endif
                    },
                    onSetDebugComposerMode: { mode in
                        #if DEBUG
                        guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1" else {
                            return
                        }
                        switch mode {
                        case "reply":
                            editingMessage = nil
                            replyingToMessage = visibleMessages.first(where: { !$0.isDeleted })
                        case "edit":
                            replyingToMessage = nil
                            editingMessage = visibleMessages.last(where: { $0.senderID == localIdentity && !$0.isDeleted })
                                ?? visibleMessages.first(where: { !$0.isDeleted })
                        case "clear":
                            replyingToMessage = nil
                            editingMessage = nil
                        default:
                            break
                        }
                        #endif
                    }
                )
                #else
                nil
                #endif
            }()
        )
    }

    // MARK: - Timeline Components

    private var loadEarlierHeader: some View {
        HStack {
            Spacer()
            Button {
                if foldedOlderCount > 0 {
                    visibleWindowLimit += MumboChatStyle.autoFoldMessageWindow
                    scheduleAutoFoldIfNeeded()
                } else {
                    Task { await onLoadMoreHistory?() }
                }
            } label: {
                Group {
                    if isLoadingHistory {
                        ProgressView()
                            .controlSize(.small)
                    } else if foldedOlderCount > 0 {
                        Label("Show earlier messages (\(foldedOlderCount))", systemImage: "clock.arrow.circlepath")
                            .font(.caption.weight(.medium))
                    } else {
                        Label("Load earlier messages", systemImage: "clock.arrow.circlepath")
                            .font(.caption.weight(.medium))
                    }
                }
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .modifier(ChatGlassCapsuleModifier(isElevated: false))
            }
            .buttonStyle(.plain)
            .disabled(isLoadingHistory)
            Spacer()
        }
        .padding(.vertical, 6)
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(isJoined
                ? "No messages in #\(channel.name) yet."
                : "Join #\(channel.name) to chat with participants in this room.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
        .padding(.horizontal, 24)
        .contentShape(Rectangle())
        .onTapGesture {
            dismissComposerFocus()
        }
    }

    private func systemEventPill(_ event: MumboChatMessage) -> some View {
        HStack {
            Spacer()
                .contentShape(Rectangle())
                .onTapGesture { dismissComposerFocus() }
            HStack(spacing: 6) {
                Image(systemName: systemEventIcon(event.systemEventKey))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(event.body)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(event.sentAt, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .modifier(ChatGlassCapsuleModifier(isElevated: false))
            Spacer()
                .contentShape(Rectangle())
                .onTapGesture { dismissComposerFocus() }
        }
        .padding(.vertical, 2)
        .accessibilityLabel(event.body)
    }

    private func systemEventIcon(_ key: String?) -> String {
        guard let key else { return "info.circle" }
        if key.hasPrefix("join:") { return "person.badge.plus" }
        if key.hasPrefix("leave:") { return "person.badge.minus" }
        return "arrow.left.arrow.right"
    }

    private func resolvedParticipant(for group: MumboMessageGroup) -> MumboParticipant {
        let isMine = (group.senderID == localIdentity)
        let isPM = (group.kind == .directMessage)
        let targetID: String
        let targetName: String
        if isPM && isMine {
            targetID = group.recipientID ?? group.senderID
            targetName = group.recipientName ?? group.recipientID ?? "user"
        } else {
            targetID = group.senderID
            targetName = group.senderName
        }
        if let existing = participants.first(where: { $0.id == targetID }) {
            return existing
        }
        return MumboParticipant(
            id: targetID,
            displayName: targetName,
            channelID: channel.id,
            isSelf: targetID == localIdentity
        )
    }

    private func stickyGroupHeader(
        _ group: MumboMessageGroup,
        isElevated: Bool = false,
        isPinnedOverlay: Bool = false
    ) -> some View {
        let isMine = (group.senderID == localIdentity)
        let isDedicatedDM = (directMessageTarget != nil)
        let isLegacyPMCard = (group.kind == .directMessage) && !isDedicatedDM
        let social = isMine ? nil : socialPreferences[group.senderID]
        let isFriend = social?.isFriend ?? false
        let customNote = social?.note
        let targetParticipant = resolvedParticipant(for: group)
        let headerMetrics = MumboChatHeaderMetrics.resolve(
            contentHeight: scaledHeaderCapsuleHeight,
            padding: scaledHeaderAvatarInset
        )
        let popoverBinding = Binding<Bool>(
            get: {
                isPinnedOverlay
                    ? inspectingPinnedProfileGroupID == group.id
                    : inspectingProfileGroupID == group.id
            },
            set: { isPresented in
                if !isPresented {
                    if isPinnedOverlay && inspectingPinnedProfileGroupID == group.id {
                        inspectingPinnedProfileGroupID = nil
                    } else if !isPinnedOverlay && inspectingProfileGroupID == group.id {
                        inspectingProfileGroupID = nil
                    }
                }
            }
        )
        return HStack(spacing: 8) {
            if isMine && !isLegacyPMCard {
                if isPinnedOverlay {
                    Spacer(minLength: MumboChatStyle.oppositeBubbleMinSpacer)
                } else {
                    Spacer(minLength: MumboChatStyle.oppositeBubbleMinSpacer)
                        .contentShape(Rectangle())
                        .onTapGesture { dismissComposerFocus() }
                }
            }

            Button {
                if isPinnedOverlay {
                    inspectingPinnedProfileGroupID = group.id
                } else {
                    inspectingProfileGroupID = group.id
                }
            } label: {
                HStack(spacing: 7) {
                    if isLegacyPMCard {
                        Image(systemName: "envelope.fill")
                            .font(.caption)
                            .foregroundStyle(.purple)
                        Text(isMine ? "PM to \(group.recipientName ?? group.recipientID ?? "user")" : "PM from \(group.senderName)")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.purple)
                            .lineLimit(1)
                    } else {
                        avatarInitial(
                            name: group.senderName,
                            isMine: isMine,
                            diameter: headerMetrics.avatarDiameter
                        )
                        if isFriend {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.pink)
                                .accessibilityLabel("Friend")
                        }
                        Text(group.senderName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(isMine ? Color.accentColor : (isFriend ? Color.pink : .primary))
                            .lineLimit(1)
                    }
                    if let customNote {
                        HStack(spacing: 3) {
                            Image(systemName: "note.text")
                                .font(.system(size: 10))
                            Text(customNote)
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .accessibilityLabel("Note: \(customNote)")
                    }
                }
                .padding(.leading, isLegacyPMCard ? MumboChatStyle.headerHorizontalPadding : headerMetrics.avatarInset)
                .padding(.trailing, MumboChatStyle.headerHorizontalPadding)
                .padding(.vertical, isLegacyPMCard ? MumboChatStyle.headerVerticalPadding : headerMetrics.avatarInset)
                .frame(height: isLegacyPMCard ? nil : headerMetrics.capsuleHeight)
                .contentShape(Capsule())
                .modifier(ChatGlassCapsuleModifier(isElevated: isElevated))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows user profile")
            .popover(isPresented: popoverBinding, arrowEdge: .trailing) {
                UserProfileInspectorPopover(
                    participant: targetParticipant,
                    initialProfile: userProfilesByID[targetParticipant.id],
                    serverKey: avatarServerKey,
                    identity: avatarIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionKey: avatarVersionsByID[targetParticipant.id],
                    onLoadProfile: onLoadUserProfile,
                    onLoadAvatar: onLoadUserAvatar,
                    onSendDirectMessage: (!targetParticipant.isSelf && (onStartDirectMessageFromProfile != nil || onStartDirectMessage != nil)) ? {
                        if isPinnedOverlay {
                            inspectingPinnedProfileGroupID = nil
                        } else {
                            inspectingProfileGroupID = nil
                        }
                        if let onStartDirectMessageFromProfile {
                            onStartDirectMessageFromProfile(targetParticipant)
                        } else {
                            onStartDirectMessage?(
                                DirectMessageTarget(
                                    identity: targetParticipant.id,
                                    displayName: targetParticipant.displayName
                                )
                            )
                        }
                    } : nil,
                    onResetUserBio: onResetUserBio
                )
            }
            .contextMenu {
                if !isMine, let onStartDirectMessage {
                    Button {
                        onStartDirectMessage(
                            DirectMessageTarget(
                                identity: group.senderID,
                                displayName: group.senderName
                            )
                        )
                    } label: {
                        Label(String(localized: "Direct Message"), systemImage: "envelope")
                    }
                }
            }

            if !isMine || isLegacyPMCard {
                if isPinnedOverlay {
                    Spacer(minLength: MumboChatStyle.oppositeBubbleMinSpacer)
                } else {
                    Spacer(minLength: MumboChatStyle.oppositeBubbleMinSpacer)
                        .contentShape(Rectangle())
                        .onTapGesture { dismissComposerFocus() }
                }
            }
        }
        .padding(.top, 2)
        .background {
            if !isPinnedOverlay {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { dismissComposerFocus() }
            }
        }
    }

    private func avatarInitial(name: String, isMine: Bool, diameter: CGFloat) -> some View {
        let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
        return Text(initial.isEmpty ? "?" : initial)
            .font(.system(size: max(11, (diameter * 0.48).rounded()), weight: .bold))
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(isMine ? Color.accentColor : Color.secondary, in: Circle())
    }

    private func computeTimeSeparatorIDs(
        for timeline: [MumboMessageTimelineItem],
        calendar: Calendar = .current
    ) -> Set<String> {
        MumboMessageTimelineMemoizer.computeTimeSeparatorIDs(for: timeline, calendar: calendar)
    }

    #if os(macOS)
    private func recomputePinnedHeader(for timeline: [MumboMessageTimelineItem]) {
        let isDedicatedDM = (directMessageTarget != nil)
        let defaultHeaderHeight = Double(MumboChatHeaderMetrics.defaultCapsuleHeight + 2)
        var candidates: [MumboStickySenderHeaderCalculator.Candidate] = []
        candidates.reserveCapacity(timeline.count)
        for item in timeline {
            guard case let .group(group) = item else { continue }
            let isMine = (group.senderID == localIdentity)
            let isPM = (group.kind == .directMessage)
            let showsGroupHeader = isDedicatedDM ? !isMine : (!isMine || isPM)
            guard showsGroupHeader,
                  let frame = interactionStore.stickyGroupFrames[group.id] else {
                continue
            }
            let measuredHeight = interactionStore.stickyHeaderHeights[group.id] ?? frame.headerHeight
            candidates.append(
                MumboStickySenderHeaderCalculator.Candidate(
                    groupID: group.id,
                    minY: frame.minY,
                    maxY: frame.maxY,
                    headerHeight: measuredHeight > 0 ? measuredHeight : defaultHeaderHeight,
                    hasHeader: true
                )
            )
        }
        let resolved = MumboStickySenderHeaderCalculator.resolve(
            candidates: candidates,
            topInset: interactionStore.stickyHeaderTopInset
        )
        let nextGroupID = resolved?.groupID
        let nextRoundedOffset = CGFloat(resolved?.roundedPushOffset ?? 0.0)
        if inspectingPinnedProfileGroupID != nil && inspectingPinnedProfileGroupID != nextGroupID {
            inspectingPinnedProfileGroupID = nil
        }
        if pinnedHeaderGroupID != nextGroupID {
            pinnedHeaderGroupID = nextGroupID
        }
        if pinnedHeaderRoundedOffset != nextRoundedOffset {
            pinnedHeaderRoundedOffset = nextRoundedOffset
        }
    }
    #endif

    @ViewBuilder
    private func groupMessagesStack(
        group: MumboMessageGroup,
        positions: [IMessageBubblePosition],
        latestSentMineID: UUID?,
        latestReadChannelMineID: UUID?,
        latestReadDMMineID: UUID?,
        historySenderNames: [String: String],
        watermarksByMessageID: [String: [MumboMessageReader]],
        isDedicatedDM: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: MumboChatStyle.timelineMessageSpacing) {
            ForEach(Array(group.messages.enumerated()), id: \.element.id) { idx, message in
                let pos = positions.indices.contains(idx) ? positions[idx] : .single
                let isNewArrival = hasSeededInitialMessages && !knownMessageIDs.contains(message.id)
                let scopedLatestReadID = (message.kind == .directMessage)
                    ? latestReadDMMineID
                    : latestReadChannelMineID
                messageRow(
                    message,
                    position: pos,
                    latestSentOutgoingMessageID: latestSentMineID,
                    latestReadOutgoingMessageID: scopedLatestReadID,
                    historySenderNames: historySenderNames,
                    watermarkReaders: message.serverMessageID.flatMap { watermarksByMessageID[$0] } ?? []
                )
                .modifier(
                    IMessageEntranceModifier(
                        isOutgoing: isDedicatedDM ? (message.senderID == localIdentity) : (message.senderID == localIdentity && message.kind != .directMessage),
                        shouldAnimate: isNewArrival,
                        reduceMotion: reduceMotion
                    )
                )
                .id(message.id)
            }
        }
    }

    @ViewBuilder
    private func timelineItemsContent(
        timeline: [MumboMessageTimelineItem],
        separatorIDs: Set<String>,
        positionsByGroupID: [String: [IMessageBubblePosition]],
        latestSentMineID: UUID?,
        latestReadChannelMineID: UUID?,
        latestReadDMMineID: UUID?,
        historySenderNames: [String: String],
        watermarksByMessageID: [String: [MumboMessageReader]],
        isDedicatedDM: Bool
    ) -> some View {
        if hasMoreHistory || foldedOlderCount > 0 {
            loadEarlierHeader
        }

        if timeline.isEmpty {
            if let pmTarget = directMessageTarget {
                let isPeerOnline = presenceParticipants.contains { $0.identity == pmTarget.identity }
                    || channelParticipants.contains { $0.id == pmTarget.identity }
                MumboDirectMessageEmptyStateView(
                    peerIdentity: pmTarget.identity,
                    displayName: pmTarget.displayName,
                    isOnline: isPeerOnline,
                    serverKey: avatarServerKey,
                    localIdentity: effectiveAvatarLocalIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionKey: avatarVersionsByID[pmTarget.identity],
                    onLoadAvatar: onLoadUserAvatar
                )
            } else {
                emptyStateView
            }
        } else {
            ForEach(timeline) { item in
                switch item {
                case let .systemEvent(event):
                    VStack(spacing: 6) {
                        if separatorIDs.contains(item.id) {
                            timeSeparatorHeader(for: event.sentAt)
                        }
                        systemEventPill(event)
                    }
                    .id(event.id)
                case let .group(group):
                    let isMine = (group.senderID == localIdentity)
                    let isPM = (group.kind == .directMessage)
                    let showsGroupHeader = isDedicatedDM ? !isMine : (!isMine || isPM)
                    let showSeparator = separatorIDs.contains(item.id)
                    let positions = positionsByGroupID[group.id] ?? IMessageBubblePosition.classifyGroup(group.messages)

                    #if os(iOS)
                    if showsGroupHeader {
                        // Keep `timeSeparatorHeader` outside `Section`'s `header:` closure and keep
                        // `Section` a direct child of `LazyVStack` so only the sender ID pill pins.
                        if showSeparator {
                            timeSeparatorHeader(for: group.startedAt)
                                .padding(.bottom, -(MumboChatStyle.timelineGroupSpacing - 6))
                                .id("\(item.id)-separator")
                        }
                        Section {
                            groupMessagesStack(
                                group: group,
                                positions: positions,
                                latestSentMineID: latestSentMineID,
                                latestReadChannelMineID: latestReadChannelMineID,
                                latestReadDMMineID: latestReadDMMineID,
                                historySenderNames: historySenderNames,
                                watermarksByMessageID: watermarksByMessageID,
                                isDedicatedDM: isDedicatedDM
                            )
                            .padding(.top, 6)
                            .padding(.bottom, 4)
                        } header: {
                            stickyGroupHeader(group, isElevated: true)
                        }
                        .id(item.id)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            if showSeparator {
                                timeSeparatorHeader(for: group.startedAt)
                            }
                            groupMessagesStack(
                                group: group,
                                positions: positions,
                                latestSentMineID: latestSentMineID,
                                latestReadChannelMineID: latestReadChannelMineID,
                                latestReadDMMineID: latestReadDMMineID,
                                historySenderNames: historySenderNames,
                                watermarksByMessageID: watermarksByMessageID,
                                isDedicatedDM: isDedicatedDM
                            )
                            .padding(.bottom, 4)
                        }
                        .id(item.id)
                    }
                    #else
                    VStack(alignment: .leading, spacing: 6) {
                        if showSeparator {
                            timeSeparatorHeader(for: group.startedAt)
                        }
                        if showsGroupHeader {
                            // Measure below `timeSeparatorHeader` so the macOS floating overlay pins
                            // only after the centered separator has scrolled away naturally.
                            let isPinned = (pinnedHeaderGroupID == group.id)
                            VStack(alignment: .leading, spacing: 6) {
                                stickyGroupHeader(group, isElevated: false)
                                    .opacity(isPinned ? 0 : 1)
                                    .animation(
                                        MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                                        value: isPinned
                                    )
                                    .accessibilityHidden(isPinned)
                                    .background {
                                        GeometryReader { headerGeo in
                                            Color.clear.preference(
                                                key: StickyGroupHeaderHeightKey.self,
                                                value: [group.id: Double(headerGeo.size.height)]
                                            )
                                        }
                                        .allowsHitTesting(false)
                                    }
                                groupMessagesStack(
                                    group: group,
                                    positions: positions,
                                    latestSentMineID: latestSentMineID,
                                    latestReadChannelMineID: latestReadChannelMineID,
                                    latestReadDMMineID: latestReadDMMineID,
                                    historySenderNames: historySenderNames,
                                    watermarksByMessageID: watermarksByMessageID,
                                    isDedicatedDM: isDedicatedDM
                                )
                                .padding(.bottom, 4)
                            }
                            .background {
                                GeometryReader { groupGeo in
                                    let frame = groupGeo.frame(in: .named("mumbo-chat-scroll"))
                                    let fallbackHeight = Double(MumboChatHeaderMetrics.defaultCapsuleHeight + 2)
                                    Color.clear.preference(
                                        key: StickyGroupFrameKey.self,
                                        value: [
                                            group.id: StickyGroupFrame(
                                                minY: Double(frame.minY),
                                                maxY: Double(frame.maxY),
                                                headerHeight: interactionStore.stickyHeaderHeights[group.id] ?? fallbackHeight
                                            )
                                        ]
                                    )
                                }
                                .allowsHitTesting(false)
                            }
                        } else {
                            groupMessagesStack(
                                group: group,
                                positions: positions,
                                latestSentMineID: latestSentMineID,
                                latestReadChannelMineID: latestReadChannelMineID,
                                latestReadDMMineID: latestReadDMMineID,
                                historySenderNames: historySenderNames,
                                watermarksByMessageID: watermarksByMessageID,
                                isDedicatedDM: isDedicatedDM
                            )
                            .padding(.bottom, 4)
                        }
                    }
                    .id(item.id)
                    #endif
                }
            }
        }

        if hasActiveTypingIndicator {
            HStack {
                if !typingParticipantItems.isEmpty {
                    IMessageTypingIndicatorBubble(
                        typingParticipants: typingParticipantItems,
                        ringColor: .secondarySystemBackground,
                        serverKey: avatarServerKey,
                        localIdentity: effectiveAvatarLocalIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        avatarVersionsByID: avatarVersionsByID,
                        locale: effectiveReaderLocale,
                        loadAvatar: onLoadUserAvatar
                    )
                } else {
                    IMessageTypingIndicatorBubble(participants: typingParticipants)
                }
                Spacer(minLength: MumboChatStyle.oppositeBubbleMinSpacer)
            }
            .padding(.top, 2)
            .transition(
                MumboMotionTokens.typingIndicatorTransition(reduceMotion: reduceMotion)
            )
        }
    }

    private func timeSeparatorHeader(for date: Date) -> some View {
        HStack {
            Spacer()
            Text(IMessageTimeSeparatorHelper.formattedSeparatorLabel(for: date))
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
            Spacer()
        }
        .padding(.vertical, 4)
        .accessibilityLabel("Sent \(IMessageTimeSeparatorHelper.formattedSeparatorLabel(for: date))")
    }

    private func scrollToBottomButton(action: @escaping () -> Void) -> some View {
        MessagesScrollToBottomButtonView(
            unseenCount: unseenCount,
            reduceMotion: reduceMotion,
            action: action
        )
    }

    private func messageRow(
        _ message: MumboChatMessage,
        position: IMessageBubblePosition = .single,
        latestSentOutgoingMessageID: UUID? = nil,
        latestReadOutgoingMessageID: UUID? = nil,
        historySenderNames: [String: String] = [:],
        watermarkReaders: [MumboMessageReader] = []
    ) -> some View {
        let isMine = (message.senderID == localIdentity)
        let isPM = (message.kind == .directMessage)
        let isDedicatedDM = (directMessageTarget != nil)
        let isOutgoingSide = isDedicatedDM ? isMine : (isMine && !isPM)
        let isFriend = !isMine && (socialPreferences[message.senderID]?.isFriend ?? false)
        let isFailed = (message.deliveryState == .failed)
        let usesOutgoingAccentText = isOutgoingSide && !isFailed
        let mentionHighlight = MumboMentionBubbleHighlight.resolve(
            for: message,
            localIdentity: localIdentity,
            isMine: isMine,
            isDirectMessage: isPM,
            isFailed: isFailed
        )
        let showsTextTail = position.showsTail
        let showsImageTail = message.body.isEmpty && position.showsTail
        let side: IMessageBubbleSide = isOutgoingSide ? .trailing : .leading
        let bubbleStyle: ChatBubbleGlassModifier.Style = {
            if isFailed { return .failed }
            if isDedicatedDM {
                if isMine { return .outgoing }
                if isFriend { return .friend }
                return .incoming
            }
            if isPM { return .directMessage }
            if mentionHighlight == .selfMention { return .mentionedSelf }
            if mentionHighlight == .mentionAll { return .mentionedAll }
            if isFriend { return .friend }
            if isMine { return .outgoing }
            return .incoming
        }()
        let mentionNamesByID = makeMentionDisplayNames(historySenderNames: historySenderNames)
        let readerSummary: String? = {
            guard isMine, !isPM,
                  let serverMsgID = message.serverMessageID,
                  !serverMsgID.isEmpty,
                  latestReadOutgoingMessageID == nil || message.id == latestReadOutgoingMessageID else {
                return nil
            }
            let readers = MumboReadReceiptPolicy.readersForMessage(
                cursors: channelReadCursors,
                messageID: serverMsgID,
                messageSeq: message.seq,
                excludingIdentity: localIdentity ?? message.senderID,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames
            )
            let formatted = MumboComposerLayout.localizedReaderSummary(
                readers: readers,
                locale: effectiveReaderLocale
            )
            return formatted.isEmpty ? nil : formatted
        }()
        let dmReadTimestamp: String? = {
            guard isMine, isPM else { return nil }
            return MumboReadReceiptPolicy.formatReadTimestamp(
                directPeerReceipt?.updatedAt,
                locale: effectiveReaderLocale
            )
        }()
        let deliveryCaption = IMessageDeliveryCaption.resolve(
            for: message,
            isMine: isMine,
            latestSentOutgoingMessageID: latestSentOutgoingMessageID,
            directPeerReceipt: directPeerReceipt,
            channelReadCursors: channelReadCursors,
            localIdentity: localIdentity,
            latestReadOutgoingMessageID: latestReadOutgoingMessageID,
            readerSummary: readerSummary,
            dmReadTimestamp: dmReadTimestamp
        )
        let isHoveringRow = (hoveredMessageID == message.id)
        let swipeRevealProgress = min(1.0, max(0.0, abs(swipeRevealOffset) / IMessageBubbleMetrics.swipeTimestampRevealMax))
        let timestampLabel = IMessageTimeSeparatorHelper.formattedHoverTimestamp(for: message.sentAt)
        let isHoveredWithTimestamp = MessageHoverTimestampPolicy.showsTimestamp(
            isHoveringRow: isHoveringRow,
            swipeRevealProgress: swipeRevealProgress
        )
        let normalMaxBubbleWidth: CGFloat? = scrollViewportWidth > 0
            ? max(180, scrollViewportWidth - (MumboChatStyle.timelineHorizontalPadding * 2) - MumboChatStyle.oppositeBubbleMinSpacer - IMessageBubbleMetrics.tailWidth - 16)
            : nil
        let hoverMaxBubbleWidth: CGFloat? = normalMaxBubbleWidth.map {
            $0 * MessageHoverTimestampPolicy.hoveredBubbleWidthFraction
        }
        let effectiveMaxBubbleWidth: CGFloat? = isHoveredWithTimestamp ? hoverMaxBubbleWidth : normalMaxBubbleWidth

        #if os(iOS)
        let restoredStackState = MumboPhotoStackPresentationCache.shared.state(for: message.attachmentIDs)
        let onStackStateChange: ((IMessagePhotoStackState) -> Void)? = { state in
            MumboPhotoStackPresentationCache.shared.record(state, for: message.attachmentIDs)
        }
        #else
        let restoredStackState: IMessagePhotoStackState? = nil
        let onStackStateChange: ((IMessagePhotoStackState) -> Void)? = nil
        #endif

        let bubbleMenu = makeBubbleMenuDescriptor(for: message)
        return ZStack(alignment: .trailing) {
            HStack(alignment: .bottom, spacing: isHoveredWithTimestamp ? 4 : 6) {
                if isOutgoingSide {
                    Spacer(minLength: isHoveredWithTimestamp ? 8 : MumboChatStyle.oppositeBubbleMinSpacer)
                        .contentShape(Rectangle())
                        .onTapGesture { dismissComposerFocus() }
                }

                if isOutgoingSide && isHoveredWithTimestamp {
                    Text(timestampLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .padding(.bottom, 6)
                        .transition(.opacity)
                }

                VStack(alignment: isOutgoingSide ? .trailing : .leading, spacing: 4) {
                    if !message.isDeleted, let replyToID = message.replyToID, !replyToID.isEmpty {
                        let quoteResolution = MumboQuoteResolution.resolve(
                            replyToID: replyToID,
                            in: messages
                        )
                        MumboQuotedReplyHeaderView(
                            resolution: quoteResolution,
                            isOutgoing: isOutgoingSide,
                            onTap: {
                                switch quoteResolution {
                                case let .found(original):
                                    pendingScrollToMessageID = original.id
                                case .deleted:
                                    uploadNotice = String(localized: "Original message was deleted")
                                case .unavailable:
                                    uploadNotice = String(localized: "Original message unavailable")
                                }
                            }
                        )
                        .padding(
                            side == .trailing ? .trailing : .leading,
                            IMessageBubbleMetrics.tailWidth
                        )
                    }

                    if message.isDeleted {
                        MumboDeletedMessageBubbleView()
                            .padding(
                                side == .trailing ? .trailing : .leading,
                                IMessageBubbleMetrics.tailWidth
                            )
                    } else {
                        if !message.attachmentIDs.isEmpty {
                        IMessagePhotoStackView(
                            attachmentIDs: message.attachmentIDs,
                            attachmentsByID: attachmentsByID,
                            isOutgoing: isOutgoingSide,
                            bubblePosition: position,
                            showsTail: showsImageTail,
                            openingAttachmentID: activeOpeningAttachmentID,
                            frameStore: quickLookFrameStore,
                            prefetchCache: prefetchCache,
                            initialMode: restoredStackState?.mode ?? .stack,
                            initialActiveIndex: restoredStackState?.activeIndex ?? 0,
                            onHoverChange: { attID, hovering in
                                #if os(macOS)
                                if hovering {
                                    macQuickLookController.setHovered(attID)
                                } else {
                                    macQuickLookController.clearHoveredIfMatching(attID)
                                }
                                #endif
                            },
                            onDragActiveChange: { active in
                                interactionStore.isDraggingPhotoStack = active
                                if active && interactionStore.activeDragSwipeAllowed != true && !interactionStore.isTrackpadSwipeActive && swipeRevealOffset != 0 {
                                    swipeRevealOffset = 0
                                }
                            },
                            onInteractionLockChange: { locked in
                                interactionStore.setPhotoStackHovered(message.id, locked)
                            },
                            onStackStateChange: onStackStateChange,
                            loadData: onLoadAttachmentData,
                            onLoadLivePhotoVideo: onLoadLivePhotoVideo,
                            isVoiceCallActive: isVoiceCallActive,
                            isAudioOutputMuted: isAudioOutputMuted,
                            retentionPolicy: retentionPolicy,
                            bubbleMenu: bubbleMenu,
                            onOpenQuickLook: { groupIDs, tappedIndex in
                                if groupIDs.indices.contains(tappedIndex) {
                                    let selectedID = groupIDs[tappedIndex]
                                    #if os(macOS)
                                    macQuickLookController.setSelected(selectedID)
                                    #else
                                    quickLookState.setSelected(selectedID)
                                    #endif
                                }
                                openAttachmentInNativeViewer(
                                    attachmentIDs: groupIDs,
                                    initialIndex: tappedIndex
                                )
                            }
                        )
                        .padding(
                            side == .trailing ? .trailing : .leading,
                            IMessageBubbleMetrics.tailWidth
                        )
                    }

                    if !message.body.isEmpty {
                        let emojiDisplayMode = EmojiOnlyMessageClassifier.classify(message: message)
                        if emojiDisplayMode != .standard {
                            let emojiFontSize: CGFloat = emojiDisplayMode == .singleLarge
                                ? MumboChatStyle.singleEmojiFontSize
                                : MumboChatStyle.multiEmojiFontSize
                            Text(EmojiOnlyMessageClassifier.normalizedDisplayText(for: message.body))
                                .font(.system(size: emojiFontSize))
                                .padding(.vertical, MumboChatStyle.emojiOnlyVerticalPadding)
                                .accessibilityLabel(Text(message.body))
                                #if os(macOS)
                                .onHover { hovering in
                                    interactionStore.setBubbleHovered(message.id, hovering)
                                }
                                #endif
                                .padding(
                                    side == .trailing ? .trailing : .leading,
                                    IMessageBubbleMetrics.tailWidth
                                )
                        } else {
                            RestrictedMessageBodyView(
                                text: message.body,
                                isMarkdown: message.format == .markdown,
                                isOutgoing: usesOutgoingAccentText,
                                horizontalPadding: MumboChatStyle.bubbleHorizontalPadding,
                                verticalPadding: MumboChatStyle.bubbleVerticalPadding,
                                maxWidth: effectiveMaxBubbleWidth,
                                mentionIdentities: message.mentionIdentities,
                                mentionAll: message.mentionAll,
                                localIdentity: localIdentity,
                                mentionDisplayNames: mentionNamesByID,
                                isDirectMessage: isPM,
                                onTapMention: { tappedID in
                                    openMentionProfile(
                                        identity: tappedID,
                                        messageID: message.id,
                                        historySenderNames: historySenderNames
                                    )
                                },
                                messageID: message.id,
                                bubbleMenu: bubbleMenu
                            )
                            #if os(iOS)
                            .modifier(MaxWidthCapModifier(maxWidth: isHoveredWithTimestamp ? hoverMaxBubbleWidth : nil))
                            #endif
                            .padding(
                                .leading,
                                (mentionHighlight.isHighlighted && side == .leading) ? 6 : 0
                            )
                            .modifier(
                                ChatBubbleGlassModifier(
                                    style: bubbleStyle,
                                    position: position,
                                    side: side,
                                    showsTail: showsTextTail,
                                    layoutDirection: layoutDirection
                                )
                            )
                            .popover(
                                isPresented: mentionProfilePopoverBinding(for: message.id),
                                attachmentAnchor: .rect(.bounds),
                                arrowEdge: .bottom
                            ) {
                                if let targetParticipant = inspectedMentionParticipant {
                                    UserProfileInspectorPopover(
                                        participant: targetParticipant,
                                        serverKey: avatarServerKey,
                                        identity: effectiveAvatarLocalIdentity,
                                        sessionScopeGeneration: sessionScopeGeneration,
                                        avatarVersionKey: avatarVersionsByID[targetParticipant.id],
                                        onLoadProfile: onLoadUserProfile,
                                        onLoadAvatar: onLoadUserAvatar,
                                        onSendDirectMessage: (targetParticipant.isSelf || onStartDirectMessage == nil) ? nil : {
                                            let dmTarget = DirectMessageTarget(
                                                identity: targetParticipant.id,
                                                displayName: targetParticipant.displayName
                                            )
                                            inspectedMentionParticipant = nil
                                            inspectedMentionMessageID = nil
                                            onStartDirectMessage?(dmTarget)
                                        },
                                        onResetUserBio: onResetUserBio
                                    )
                                }
                            }
                            #if os(macOS)
                            .onHover { hovering in
                                interactionStore.setBubbleHovered(message.id, hovering)
                            }
                            #endif
                            .padding(
                                side == .trailing ? .trailing : .leading,
                                IMessageBubbleMetrics.tailWidth
                            )
                        }
                    }

                    if !message.reactions.isEmpty {
                        MumboReactionPillsView(
                            reactions: message.reactions,
                            alignment: isOutgoingSide ? .trailing : .leading,
                            onToggle: { emoji in
                                guard let onToggleReaction else { return }
                                Task {
                                    let ok = await onToggleReaction(message, emoji)
                                    if !ok {
                                        uploadNotice = String(localized: "Could not update reaction. Please try again.")
                                    }
                                }
                            },
                            onAddReaction: (onToggleReaction != nil && message.serverMessageID != nil) ? {
                                reactionPickerMessageID = message.id
                            } : nil
                        )
                        .padding(
                            side == .trailing ? .trailing : .leading,
                            IMessageBubbleMetrics.tailWidth
                        )
                        .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    }
                    }

                    deliveryStatusRow(
                        for: message,
                        caption: deliveryCaption,
                        watermarkReaders: isPM ? [] : watermarkReaders,
                        historySenderNames: historySenderNames
                    )
                    .padding(
                        side == .trailing ? .trailing : .leading,
                        IMessageBubbleMetrics.tailWidth
                    )
                }
                .animation(
                    MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                    value: message.reactions.isEmpty
                )
                .overlay(
                    RoundedRectangle(cornerRadius: MumboChatStyle.bubbleCornerRadius + 2, style: .continuous)
                        .strokeBorder(
                            Color.mumboSelfAccent(for: colorScheme).opacity(highlightedMessageID == message.id ? 0.72 : 0),
                            lineWidth: 2
                        )
                        .padding(-2)
                        .allowsHitTesting(false)
                        .animation(
                            MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                            value: highlightedMessageID == message.id
                        )
                )
                .modifier(
                    MumboUnifiedBubbleContextMenuModifier(
                        descriptor: bubbleMenu
                    )
                )
                .popover(
                    isPresented: reactionPickerBinding(for: message.id),
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .top
                ) {
                    MumboQuickReactionPickerView(
                        activeEmojis: Set(message.reactions.filter(\.reactedByMe).map(\.emoji)),
                        onSelectEmoji: { emoji in
                            reactionPickerMessageID = nil
                            guard let onToggleReaction else { return }
                            Task {
                                let ok = await onToggleReaction(message, emoji)
                                if !ok {
                                    uploadNotice = String(localized: "Could not update reaction. Please try again.")
                                }
                            }
                        }
                    )
                }
                .popover(
                    isPresented: popoverInspectorBinding(for: message.id),
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .bottom
                ) {
                    let model = makeInspectorModel(for: message, historySenderNames: historySenderNames)
                    MumboMessageReaderInspectorView(
                        model: model,
                        serverKey: avatarServerKey,
                        localIdentity: effectiveAvatarLocalIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        avatarVersionsByID: avatarVersionsByID,
                        loadAvatar: onLoadUserAvatar
                    )
                    .frame(width: MumboReadReceiptUIStyle.popoverWidth)
                    .frame(maxHeight: MumboReadReceiptUIStyle.popoverMaxHeight)
                }

                if !isOutgoingSide && isHoveredWithTimestamp {
                    Text(timestampLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .padding(.bottom, 6)
                        .transition(.opacity)
                }

                if !isOutgoingSide {
                    Spacer(minLength: isHoveredWithTimestamp ? 8 : MumboChatStyle.oppositeBubbleMinSpacer)
                        .contentShape(Rectangle())
                        .onTapGesture { dismissComposerFocus() }
                }
            }
            .offset(x: swipeRevealOffset)

            if swipeRevealProgress > 0.05 {
                Text(timestampLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .opacity(swipeRevealProgress)
                    .frame(width: IMessageBubbleMetrics.swipeTimestampRevealMax - 6, alignment: .trailing)
                    .offset(x: IMessageBubbleMetrics.swipeTimestampRevealMax + swipeRevealOffset)
                    .allowsHitTesting(false)
            }
        }
        // Also covers iPadOS trackpads and mice; touch input never triggers `onHover`.
        .onHover { hovering in
            hoverDelayTask?.cancel()
            hoverDelayTask = nil
            if hovering {
                let targetID = message.id
                hoverPendingMessageID = targetID
                hoverDelayTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: MessageHoverTimestampPolicy.dwellNanoseconds)
                    guard !Task.isCancelled else { return }
                    if hoverPendingMessageID == targetID {
                        hoverPendingMessageID = nil
                    }
                    hoverDelayTask = nil
                    withAnimation(.easeOut(duration: 0.14)) {
                        hoveredMessageID = targetID
                    }
                }
            } else {
                if hoverPendingMessageID == message.id {
                    hoverPendingMessageID = nil
                }
                if hoveredMessageID == message.id {
                    withAnimation(.easeOut(duration: 0.14)) {
                        hoveredMessageID = nil
                    }
                }
            }
        }
        #if os(iOS)
        .onDisappear {
            // A recycled lazy row never receives the hover-ended event, and may leave during dwell.
            let next = MessageHoverTimestampPolicy.clearOnDisappear(
                hoveredID: hoveredMessageID,
                pendingID: hoverPendingMessageID,
                disappearingID: message.id
            )
            if next.cancelTask {
                hoverDelayTask?.cancel()
                hoverDelayTask = nil
            }
            hoverPendingMessageID = next.pendingID
            hoveredMessageID = next.hoveredID
        }
        #endif
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { dismissComposerFocus() }
        }
    }

    private func makeBubbleMenuDescriptor(for message: MumboChatMessage) -> MumboMessageBubbleMenuDescriptor {
        let canShowActions = message.kind != .systemEvent
            && message.deliveryState == .sent
            && !message.isDeleted
        let hasServerID = message.serverMessageID != nil
        let canDelete = onDeleteMessage != nil
            && hasServerID
            && (message.senderID == localIdentity || (message.kind != .directMessage && canManageMessages))
        return MumboMessageBubbleMenuDescriptor(
            messageID: message.id,
            isSystemEvent: message.kind == .systemEvent,
            isDeleted: message.isDeleted,
            fullBody: message.body,
            showsMessageActions: canShowActions,
            onCopy: { payload in
                Self.copyMessageBodyToPasteboard(payload)
            },
            onToggleReaction: (canShowActions && onToggleReaction != nil && hasServerID) ? { emoji in
                guard let onToggleReaction else { return }
                Task {
                    let ok = await onToggleReaction(message, emoji)
                    if !ok {
                        uploadNotice = String(localized: "Could not update reaction. Please try again.")
                    }
                }
            } : nil,
            onMoreEmoji: (canShowActions && onToggleReaction != nil && hasServerID) ? {
                let targetID = message.id
                DispatchQueue.main.async {
                    reactionPickerMessageID = targetID
                }
            } : nil,
            onReply: (canShowActions && hasServerID) ? {
                startReplying(to: message)
            } : nil,
            onEdit: (canShowActions && onEditMessage != nil && message.senderID == localIdentity && hasServerID) ? {
                startEditing(message)
            } : nil,
            onDelete: (canShowActions && canDelete) ? {
                pendingDeleteMessage = message
            } : nil,
            onShowReadBy: canShowActions ? {
                let targetID = message.id
                DispatchQueue.main.async {
                    inspectedMessageID = targetID
                }
            } : nil
        )
    }

    private static func copyMessageBodyToPasteboard(_ text: String) {
        #if canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    @ViewBuilder
    private func deliveryStatusRow(
        for message: MumboChatMessage,
        caption: IMessageDeliveryCaption,
        watermarkReaders: [MumboMessageReader] = [],
        historySenderNames: [String: String] = [:]
    ) -> some View {
        switch caption {
        case .none:
            if message.isEdited || !watermarkReaders.isEmpty {
                HStack(spacing: 6) {
                    if message.isEdited {
                        MumboEditedIndicatorView()
                    }
                    if !watermarkReaders.isEmpty {
                        watermarkAvatarButton(for: message, readers: watermarkReaders)
                    }
                }
            }
        case .sending:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Sending…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .delivered:
            HStack(spacing: 6) {
                if message.isEdited {
                    MumboEditedIndicatorView()
                }
                if !watermarkReaders.isEmpty {
                    watermarkAvatarButton(for: message, readers: watermarkReaders)
                }
                Text("Delivered")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
                    .accessibilityLabel(Text("Delivered"))
            }
        case .read:
            dmReadReceiptButton(for: message, timeText: nil, historySenderNames: historySenderNames)
        case let .readAt(timeText):
            dmReadReceiptButton(for: message, timeText: timeText, historySenderNames: historySenderNames)
        case let .readBy(count):
            Button {
                inspectedMessageID = message.id
            } label: {
                HStack(spacing: 6) {
                    if !watermarkReaders.isEmpty {
                        readerAvatarStack(readers: watermarkReaders)
                    }
                    Text("Read by \(count)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 1)
            .accessibilityLabel(Text("Read by \(count)"))
            .accessibilityHint(Text(String(localized: "Shows who has read this message")))
        case let .readSummary(text, _):
            Button {
                inspectedMessageID = message.id
            } label: {
                HStack(spacing: 6) {
                    if !watermarkReaders.isEmpty {
                        readerAvatarStack(readers: watermarkReaders)
                    }
                    Text(text)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 1)
            .accessibilityLabel(Text(text))
            .accessibilityHint(Text(String(localized: "Shows who has read this message")))
        case let .failed(reason):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                Text(reason)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                if let onRetryMessage {
                    Button("Retry") {
                        Task { _ = await onRetryMessage(message) }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func readerAvatarStack(readers: [MumboMessageReader]) -> some View {
        MumboReaderAvatarStackView(
            readers: readers,
            ringColor: .secondarySystemBackground,
            serverKey: avatarServerKey,
            localIdentity: effectiveAvatarLocalIdentity,
            sessionScopeGeneration: sessionScopeGeneration,
            avatarVersionsByID: avatarVersionsByID,
            locale: effectiveReaderLocale,
            loadAvatar: onLoadUserAvatar
        )
    }

    private func watermarkAvatarButton(
        for message: MumboChatMessage,
        readers: [MumboMessageReader]
    ) -> some View {
        Button {
            inspectedMessageID = message.id
        } label: {
            readerAvatarStack(readers: readers)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
        .accessibilityHint(Text(String(localized: "Shows who has read this message")))
    }

    private func dmReadReceiptButton(
        for message: MumboChatMessage,
        timeText: String?,
        historySenderNames: [String: String]
    ) -> some View {
        let peerID = directPeerReceipt?.identity ?? message.recipientID ?? ""
        let peerDisplayName = MumboReadReceiptPolicy.resolveReaderDisplayName(
            identity: peerID,
            cursorDisplayName: directPeerReceipt?.displayName ?? directMessageTarget?.displayName,
            socialPreferences: socialPreferences,
            presenceParticipants: presenceParticipants,
            channelParticipants: channelParticipants,
            historySenderNames: historySenderNames
        )
        let avatarLoader: ((String, String?) async throws -> Data?)? =
            (directPeerReceipt?.hasAvatar == false) ? nil : onLoadUserAvatar
        let captionText: String = {
            if let timeText, !timeText.isEmpty {
                return String(localized: "Read · \(timeText)")
            }
            return String(localized: "Read")
        }()
        return Button {
            inspectedMessageID = message.id
        } label: {
            HStack(spacing: 5) {
                if !peerID.isEmpty {
                    MumboAvatarView(
                        userID: peerID,
                        displayName: peerDisplayName,
                        size: MumboReadReceiptUIStyle.miniAvatarSize,
                        serverKey: avatarServerKey,
                        identity: effectiveAvatarLocalIdentity,
                        sessionScopeGeneration: sessionScopeGeneration,
                        versionKey: avatarVersionsByID[peerID] ?? directPeerReceipt?.avatarETag,
                        usesInitialFallback: true,
                        loadAvatar: avatarLoader
                    )
                    .overlay {
                        Circle()
                            .strokeBorder(
                                Color.secondarySystemBackground,
                                lineWidth: MumboReadReceiptUIStyle.miniAvatarRingWidth
                            )
                    }
                    .accessibilityHidden(true)
                }
                Text(captionText)
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 1)
        .accessibilityLabel(Text("\(peerDisplayName), \(captionText)"))
        .accessibilityHint(Text(String(localized: "Shows who has read this message")))
    }

    // MARK: - Composer & Image Intake

    private struct ComposerBannersAnimationState: Equatable {
        let activeNotice: String?
        let isMentionPopoverVisible: Bool
        let showsGuestDMBanner: Bool
        let editingMessageID: UUID?
        let replyingMessageID: UUID?
    }

    private var composerBannersAnimationState: ComposerBannersAnimationState {
        ComposerBannersAnimationState(
            activeNotice: activePreviewNotice ?? uploadNotice,
            isMentionPopoverVisible: isMentionPopoverVisible,
            showsGuestDMBanner: shouldShowGuestDirectMessageBanner,
            editingMessageID: editingMessage?.id,
            replyingMessageID: replyingToMessage?.id
        )
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let activeNotice = activePreviewNotice ?? uploadNotice {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Text(activeNotice)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        previewNotice = nil
                        uploadNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notice")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.10), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.red.opacity(0.28), lineWidth: 1))
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            }

            if isMentionPopoverVisible {
                MumboMentionAutocompletePopover(
                    candidates: filteredMentionCandidates,
                    selectedIndex: mentionSelectedIndex,
                    serverKey: avatarServerKey,
                    localIdentity: effectiveAvatarLocalIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionsByID: avatarVersionsByID,
                    loadAvatar: onLoadUserAvatar,
                    onSelect: { candidate in
                        acceptMentionCandidate(candidate)
                    }
                )
                .padding(.bottom, MumboMentionUIStyle.popoverBottomSpacing - 8)
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            }

            if shouldShowGuestDirectMessageBanner {
                MumboGuestDirectMessageBannerView(onSignIn: onOpenAccountAuth)
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            }

            if let editing = editingMessage {
                MumboComposerActionBannerView(
                    mode: .edit(preview: MumboMessageActionsStyle.previewText(for: editing)),
                    onCancel: { cancelEditing() }
                )
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            } else if let replying = replyingToMessage {
                MumboComposerActionBannerView(
                    mode: .reply(
                        senderName: replying.senderName,
                        preview: MumboMessageActionsStyle.previewText(for: replying)
                    ),
                    onCancel: { replyingToMessage = nil }
                )
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            }

            HStack(alignment: .bottom, spacing: 8) {
                composerPlusMenuButton

                VStack(alignment: .leading, spacing: 0) {
                    if !attachmentQueue.items.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .bottom, spacing: 10) {
                                ForEach(attachmentQueue.items) { item in
                                    pendingAttachmentTile(item)
                                        .transition(MumboMotionTokens.attachmentTileTransition(reduceMotion: reduceMotion))
                                }
                            }
                            .animation(
                                MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                                value: attachmentQueue.items.map(\.localID)
                            )
                            .padding(.top, 6)
                            .padding(.trailing, 6)
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                        .mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft, hasContent: !attachmentQueue.items.isEmpty)
                        .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))

                        Divider()
                            .padding(.horizontal, 12)
                            .transition(.opacity)
                    }

                    HStack(alignment: .bottom, spacing: 6) {
                        PasteInterceptingTextInput(
                            text: $draftText,
                            placeholder: composerPlaceholder,
                            isEnabled: isJoined && !isSending,
                            isFocused: $isComposerFocused,
                            isQuickLookOpen: isQuickLookOpen,
                            isMentionPopoverOpen: isMentionPopoverVisible,
                            isEditingMessage: editingMessage != nil,
                            pendingCaretUTF16Offset: pendingCaretUTF16Offset,
                            maxLines: 5,
                            minHeight: max(18, MumboChatStyle.composerButtonSize - 16),
                            accessibilityLabel: composerPlaceholder,
                            remainingCapacity: { attachmentQueue.remainingCapacity },
                            canQuickEditLastMessage: { resolveQuickEditTarget() != nil },
                            onSubmit: { submit() },
                            onPasteImages: { images, totalCount in
                                handlePastedImages(images, totalCount: totalCount)
                            },
                            onPasteImageURLs: { urls, totalCount in
                                handlePastedImageURLs(urls, totalCount: totalCount)
                            },
                            onDismissFocus: {
                                if editingMessage != nil {
                                    cancelEditing()
                                } else if replyingToMessage != nil {
                                    replyingToMessage = nil
                                } else {
                                    dismissComposerFocus()
                                }
                            },
                            onCaretChange: { offset in
                                caretUTF16Offset = offset
                                refreshActiveMentionQuery(caret: offset)
                            },
                            onMentionKeyAction: { action in
                                handleMentionKeyAction(action)
                            },
                            onQuickEditLastMessage: {
                                guard let target = resolveQuickEditTarget() else { return }
                                startEditing(target)
                            },
                            onCancelEdit: {
                                if editingMessage != nil {
                                    cancelEditing()
                                }
                            },
                            onConsumePendingCaret: {
                                pendingCaretUTF16Offset = nil
                            }
                        )
                        .onChange(of: draftText) { _, newValue in
                            if !isComposerFocused {
                                refreshActiveMentionQuery(caret: newValue.utf16.count)
                            } else if caretUTF16Offset > newValue.utf16.count {
                                caretUTF16Offset = newValue.utf16.count
                                refreshActiveMentionQuery(caret: caretUTF16Offset)
                            }
                            handleDraftTypingChange(newValue)
                        }
                        .onChange(of: isComposerFocused) { wasFocused, nowFocused in
                            if wasFocused && !nowFocused {
                                emitTypingChanged(false)
                            }
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: MumboChatStyle.composerButtonSize, alignment: .leading)

                        if MumboComposerLayout.showsEmbeddedSendButton(canSubmit: canSubmit) {
                            Button {
                                submit()
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Color.white)
                                    .frame(
                                        width: MumboChatStyle.composerEmbeddedSendButtonSize,
                                        height: MumboChatStyle.composerEmbeddedSendButtonSize
                                    )
                                    .modifier(ChatSendButtonModifier(isEnabled: true))
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, MumboChatStyle.composerSendButtonInset)
                            .accessibilityLabel(Text("Send message"))
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .scale(scale: 0.72, anchor: .center).combined(with: .opacity)
                            )
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, MumboComposerLayout.showsEmbeddedSendButton(canSubmit: canSubmit) ? MumboChatStyle.composerSendButtonInset : 14)
                    .frame(minHeight: MumboChatStyle.composerButtonSize)
                }
                .contentShape(RoundedRectangle(cornerRadius: MumboChatStyle.composerFieldCornerRadius, style: .continuous))
                .onTapGesture {
                    if isJoined && !isSending {
                        isComposerFocused = true
                    }
                }
                .modifier(ChatComposerFieldGlassModifier(isFocused: isComposerFocused))
                .animation(
                    MumboComposerLayout.sendButtonAnimation(reduceMotion: reduceMotion),
                    value: canSubmit
                )
                .animation(
                    MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion),
                    value: attachmentQueue.items.isEmpty
                )
            }
        }
        .animation(
            MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion),
            value: composerBannersAnimationState
        )
        .padding(.horizontal, MumboChatStyle.composerHorizontalPadding)
        .padding(.vertical, MumboChatStyle.composerVerticalPadding)
        .background {
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissComposerFocus()
                    }
                GeometryReader { geo in
                    Color.clear.preference(
                        key: ComposerTopOffsetKey.self,
                        value: geo.frame(in: .named("mumbo-chat-scroll")).minY
                    )
                }
                .allowsHitTesting(false)
                LinearGradient(
                    colors: [
                        Color.clear,
                        (colorScheme == .light ? Color.white : Color.black).opacity(0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
        }
    }

    private var composerPlusMenuButton: some View {
        let canAttach = onUploadImage != nil && isJoined && !isSending && !attachmentQueue.isFull
        return ZStack(alignment: .topTrailing) {
            #if os(macOS)
            MacComposerPlusMenuButton(
                isJoined: isJoined,
                isLiveActive: isLiveActive,
                canShareScreen: canShareScreen,
                canUseCamera: canUseCamera,
                isScreenShareEnabled: isScreenShareEnabled,
                isCameraEnabled: isCameraEnabled,
                canAttach: canAttach,
                hasUploadImage: onUploadImage != nil,
                streamCount: streamCount,
                onOpenGoLive: onOpenGoLive,
                onToggleScreenShare: onToggleScreenShare,
                onOpenWHIP: onOpenWHIP,
                onToggleCamera: onToggleCamera,
                onSendImage: { showingImageImporter = true },
                onSendFile: { showingFileImporter = true },
                onOpenStreamsPanel: onOpenStreamsPanel
            )
            .frame(
                width: MumboChatStyle.composerPlusButtonSize,
                height: MumboChatStyle.composerPlusButtonSize
            )
            .contentShape(Circle())
            .modifier(ChatCircularGlassButtonModifier())
            .help("Add attachment or media action")
            .accessibilityLabel(Text("Add"))
            #else
            Menu {
                if let onOpenGoLive {
                    Button {
                        onOpenGoLive()
                    } label: {
                        Label(isLiveActive ? "Live" : "Go Live", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(!isJoined)
                }

                if let onToggleScreenShare {
                    Button {
                        onToggleScreenShare()
                    } label: {
                        Label(
                            isScreenShareEnabled ? "Stop Share" : "Share Screen",
                            systemImage: isScreenShareEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle"
                        )
                    }
                    .disabled(!isJoined || (!canShareScreen && !isScreenShareEnabled))
                }

                if let onOpenWHIP {
                    Button {
                        onOpenWHIP()
                    } label: {
                        Label("WHIP Stream", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(!isJoined)
                }

                if let onToggleCamera {
                    Button {
                        onToggleCamera()
                    } label: {
                        Label(
                            isCameraEnabled ? "Cam Off" : "Camera",
                            systemImage: isCameraEnabled ? "video.fill" : "video.slash"
                        )
                    }
                    .disabled(!isJoined || (!canUseCamera && !isCameraEnabled))
                }

                if onUploadImage != nil {
                    Divider()
                    #if os(iOS)
                    if LivePhotoCameraPolicy.showsTakePhotoMenuItem(isIOS: true, hasUploadImage: true) {
                        Button {
                            iosCameraTargetChannelID = channel.id
                            showingIOSCamera = true
                        } label: {
                            Label("Take Photo", systemImage: "camera")
                        }
                        .disabled(!canAttach)
                    }

                    Button {
                        showingIOSPhotosPicker = true
                    } label: {
                        Label("Photo Library", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(!canAttach)
                    #endif

                    Button {
                        showingImageImporter = true
                    } label: {
                        Label("Send Image", systemImage: "photo.badge.plus")
                    }
                    .disabled(!canAttach)

                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("Send File", systemImage: "paperclip")
                    }
                    .disabled(!canAttach)
                }

                if let onOpenStreamsPanel {
                    Divider()
                    Button {
                        onOpenStreamsPanel()
                    } label: {
                        Label(
                            streamCount > 0 ? "Streams (\(streamCount))" : "Streams",
                            systemImage: "arrow.up.arrow.down.circle"
                        )
                    }
                    .disabled(!isJoined)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isLiveActive ? LiveStageVisualTokens.liveRedColor : (isJoined ? Color.primary : Color.secondary))
                    .frame(
                        width: MumboChatStyle.composerPlusButtonSize,
                        height: MumboChatStyle.composerPlusButtonSize
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .frame(
                width: MumboChatStyle.composerPlusButtonSize,
                height: MumboChatStyle.composerPlusButtonSize
            )
            .modifier(ChatCircularGlassButtonModifier())
            .help("Add attachment or media action")
            .accessibilityLabel(Text("Add"))
            #endif

            if streamCount > 0 {
                Text(streamCount > 99 ? "99+" : "\(streamCount)")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, streamCount > 9 ? 4 : 0)
                    .frame(minWidth: 15, minHeight: 15)
                    .background(Color.accentColor, in: Capsule())
                    .offset(x: 4, y: -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .fixedSize()
    }

    private func pendingAttachmentTile(_ item: PendingAttachmentQueueItem) -> some View {
        let isFailed = item.status.isFailed
        let isInFlight = item.status.isInFlight
        let shape = RoundedRectangle(cornerRadius: MumboChatStyle.pendingAttachmentCornerRadius, style: .continuous)
        let tileSize: CGSize = {
            if let img = item.preview, let srcSize = MumboImageAspectSizer.pixelSize(of: img) {
                return MumboImageAspectSizer.cardSize(
                    width: srcSize.width,
                    height: srcSize.height,
                    maxWidth: MumboChatStyle.pendingImageMaxWidth,
                    maxHeight: MumboChatStyle.pendingImageMaxHeight,
                    minTapDimension: MumboImageAspectSizer.pendingMinDimension
                )
            }
            return CGSize(width: 56, height: 56)
        }()
        return ZStack(alignment: .topTrailing) {
            ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.fill(Color.systemGray5.opacity(item.preview == nil ? 0.85 : 0.35)))

                if let img = item.preview {
                    Image(platformImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: tileSize.width, height: tileSize.height)
                        .clipShape(shape)
                        .opacity(isInFlight ? 0.55 : 1.0)
                } else if !isInFlight && !isFailed {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }

                if LivePhotoCameraPolicy.shouldShowStagedLiveBadge(
                    isQueuedLivePhoto: item.isLivePhoto,
                    uploadedAttachment: item.status.uploadedAttachment
                ) {
                    MumboLiveBadgePill(isPlaying: false, isCompact: true)
                        .padding(LivePhotoCameraTokens.stagedBadgeInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .allowsHitTesting(false)
                }

                switch item.status {
                case .compressing:
                    VStack(spacing: 2) {
                        ProgressView().controlSize(.small)
                        Text("Opt…")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(4)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                case .uploading:
                    VStack(spacing: 2) {
                        ProgressView().controlSize(.small)
                        Text("Up…")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(4)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                case .uploaded:
                    EmptyView()
                case let .failed(reason):
                    Button {
                        retryAttachment(localID: item.localID)
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.white)
                            Text("Retry")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: tileSize.width, height: tileSize.height)
                        .background(Color.red.opacity(0.65), in: shape)
                    }
                    .buttonStyle(.plain)
                    .help("Retry upload: \(reason)")
                    .accessibilityLabel("Retry failed attachment upload")
                }
            }
            .frame(width: tileSize.width, height: tileSize.height)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(isFailed ? Color.red.opacity(0.85) : Color.primary.opacity(0.10), lineWidth: isFailed ? 1.5 : 1)
            )
            .help(item.status.failureMessage ?? item.filename)

            Button {
                cancelAndRemoveAttachment(localID: item.localID)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.white, .black.opacity(0.70))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .accessibilityLabel(isInFlight ? "Cancel attachment upload" : "Remove attachment")
        }
    }

    private func dismissComposerFocus() {
        guard MumboPasteInspector.shouldDismissFocusOnBlankClick(
            isComposerFocused: isComposerFocused,
            isQuickLookOpen: isQuickLookOpen,
            isInteractiveControlHit: false
        ) else {
            return
        }
        isComposerFocused = false
        emitTypingChanged(false)
        #if os(macOS)
        NSApp.keyWindow?.makeFirstResponder(nil)
        #elseif os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func openAttachmentByID(_ attachmentID: String) {
        if let prefetchCache {
            switch MumboQuickLookOpenGate.evaluate(state: prefetchCache.originalDownloadState(for: attachmentID)) {
            case .allowed:
                break
            case .blockedDownloading, .retryRequired, .blockedExpired:
                return
            case .blockedNotReady:
                if let onLoadAttachmentData {
                    prefetchCache.enqueueEagerOriginalDownloads(
                        attachmentIDs: [attachmentID],
                        metadataByID: attachmentsByID,
                        loadData: onLoadAttachmentData
                    )
                }
                return
            }
        }
        for message in visibleMessages {
            if let index = message.attachmentIDs.firstIndex(of: attachmentID) {
                openAttachmentInNativeViewer(
                    attachmentIDs: message.attachmentIDs,
                    initialIndex: index
                )
                return
            }
        }
        openAttachmentInNativeViewer(attachmentIDs: [attachmentID], initialIndex: 0)
    }

    private func dismissQuickLookForChannelSwitch() {
        #if os(macOS)
        macQuickLookController.resetForChannelSwitch()
        isMacQuickLookOpen = false
        #elseif os(iOS)
        quickLookSession = nil
        cleanupIOSQuickLookSession()
        quickLookState.resetForChannelSwitch()
        prefetchCache?.clearForChannelSwitch()
        #endif
        // Individual `QuickLookThumbnailFrameProbe` views unregister themselves by owner on
        // dismantle; calling `clearAll()` here wipes newly mounted probes for the target channel.
    }

    #if os(iOS)
    private func cleanupIOSQuickLookSession() {
        quickLookState.close()
        openingAttachmentID = nil
        previewExporterHolder.cleanupAndReset()
        onCleanupGalleryPreviews?()
    }
    #endif

    private func openAttachmentInNativeViewer(
        attachmentIDs: [String],
        initialIndex: Int
    ) {
        guard let onLoadAttachmentData,
              attachmentIDs.indices.contains(initialIndex) else {
            return
        }
        let targetID = attachmentIDs[initialIndex]
        if let prefetchCache {
            switch MumboQuickLookOpenGate.evaluate(state: prefetchCache.originalDownloadState(for: targetID)) {
            case .allowed:
                break
            case .blockedDownloading, .retryRequired, .blockedExpired:
                return
            case .blockedNotReady:
                prefetchCache.enqueueEagerOriginalDownloads(
                    attachmentIDs: attachmentIDs,
                    metadataByID: attachmentsByID,
                    loadData: onLoadAttachmentData
                )
                return
            }
        }
        previewNotice = nil

        if let targetMeta = attachmentsByID[targetID], targetMeta.isLivePhoto, onLoadLivePhotoVideo != nil {
            fullscreenLivePhotoAttachment = targetMeta
            return
        }

        #if os(macOS)
        macQuickLookController.prefetchCache = prefetchCache
        macQuickLookController.present(
            attachmentIDs: attachmentIDs,
            initialIndex: initialIndex,
            metadataByID: attachmentsByID,
            requireCachedOriginal: prefetchCache != nil,
            loadData: onLoadAttachmentData
        )
        #elseif os(iOS)
        // Zero-wait local-disk fast path when eager `.original` cache already holds `targetID`.
        if let prefetchCache, let cachedURL = prefetchCache.cachedOriginalFileURL(for: targetID) {
            var items: [NativeQuickLookItem] = []
            var resolvedIndex = 0
            for (idx, attID) in attachmentIDs.enumerated() {
                if idx == initialIndex {
                    resolvedIndex = items.count
                    items.append(
                        NativeQuickLookItem(
                            attachmentID: attID,
                            fileURL: cachedURL,
                            pixelSize: prefetchCache.cachedOriginalPixelSize(for: attID)
                        )
                    )
                } else if let siblingURL = prefetchCache.cachedOriginalFileURL(for: attID) {
                    items.append(
                        NativeQuickLookItem(
                            attachmentID: attID,
                            fileURL: siblingURL,
                            pixelSize: prefetchCache.cachedOriginalPixelSize(for: attID)
                        )
                    )
                }
            }
            guard quickLookState.beginOpen(
                attachmentIDs: items.map(\.attachmentID),
                initialIndex: resolvedIndex
            ) != nil else {
                return
            }
            openingAttachmentID = nil
            quickLookSession = NativeQuickLookSession(
                items: items,
                initialIndex: resolvedIndex,
                fillsSourceFrame: attachmentIDs.count > 1
            )
            return
        }

        openingAttachmentID = targetID
        let exporter = previewExporterHolder.beginNewSessionExporter()
        guard let generation = quickLookState.beginOpen(
            attachmentIDs: attachmentIDs,
            initialIndex: initialIndex
        ) else {
            exporter.cleanup()
            openingAttachmentID = nil
            return
        }
        let metadataSnapshot = attachmentsByID

        Task { @MainActor in
            defer {
                if quickLookState.shouldApplyAsyncResult(for: generation),
                   openingAttachmentID == targetID {
                    openingAttachmentID = nil
                }
            }
            do {
                let data = try await onLoadAttachmentData(targetID, .original)
                guard quickLookState.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }
                let meta = metadataSnapshot[targetID]
                let fileURL = try exporter.exportPreviewData(
                    data,
                    preferredName: "mumbo-\(targetID)",
                    mimeType: meta?.mimeType
                )
                var items: [NativeQuickLookItem] = []
                var resolvedIndex = 0
                for (idx, attID) in attachmentIDs.enumerated() {
                    guard quickLookState.shouldApplyAsyncResult(for: generation) else {
                        exporter.cleanup()
                        return
                    }
                    if idx == initialIndex {
                        resolvedIndex = items.count
                        items.append(NativeQuickLookItem(attachmentID: attID, fileURL: fileURL))
                    } else if let siblingData = try? await onLoadAttachmentData(attID, .original),
                              quickLookState.shouldApplyAsyncResult(for: generation),
                              let siblingURL = try? exporter.exportPreviewData(
                                siblingData,
                                preferredName: "mumbo-\(attID)",
                                mimeType: metadataSnapshot[attID]?.mimeType
                              ) {
                        items.append(NativeQuickLookItem(attachmentID: attID, fileURL: siblingURL))
                    }
                }
                guard quickLookState.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }
                quickLookSession = NativeQuickLookSession(
                    items: items.isEmpty ? [NativeQuickLookItem(attachmentID: targetID, fileURL: fileURL)] : items,
                    initialIndex: resolvedIndex,
                    fillsSourceFrame: attachmentIDs.count > 1
                )
            } catch {
                guard quickLookState.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }
                quickLookState.close()
                exporter.cleanup()
                previewNotice = "Failed to open image: \(error.localizedDescription)"
            }
        }
        #endif
    }

    private var composerPlaceholder: String {
        if !isJoined { return "Join channel to send messages…" }
        if let pm = directMessageTarget { return "Message \(pm.displayName)" }
        return "Message #\(channel.name)"
    }

    private var canSubmit: Bool {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if editingMessage != nil {
            return isJoined && !isSending && !trimmed.isEmpty
        }
        return attachmentQueue.canSubmit(
            trimmedDraft: trimmed,
            isJoined: isJoined,
            isSending: isSending
        )
    }

    private func reactionPickerBinding(for messageID: UUID) -> Binding<Bool> {
        Binding(
            get: { reactionPickerMessageID == messageID },
            set: { isPresented in
                if !isPresented && reactionPickerMessageID == messageID {
                    reactionPickerMessageID = nil
                }
            }
        )
    }

    private func startReplying(to message: MumboChatMessage) {
        editingMessage = nil
        replyingToMessage = message
        isComposerFocused = true
    }

    private func resolveQuickEditTarget() -> MumboChatMessage? {
        guard onEditMessage != nil,
              isJoined,
              !isSending,
              editingMessage == nil,
              replyingToMessage == nil,
              attachmentQueue.items.isEmpty,
              draftText.isEmpty else {
            return nil
        }
        return MumboMessageQuickEditResolver.latestEditableMessage(
            in: filteredMessages,
            localIdentity: localIdentity
        )
    }

    private func startEditing(_ message: MumboChatMessage) {
        replyingToMessage = nil
        editingMessage = message
        suppressTypingOnNextDraftChange = true
        draftText = message.body
        caretUTF16Offset = message.body.utf16.count
        pendingCaretUTF16Offset = message.body.utf16.count
        isComposerFocused = true
        pendingScrollToMessageID = message.id
    }

    private func cancelEditing() {
        editingMessage = nil
        suppressTypingOnNextDraftChange = true
        draftText = ""
        resetMentionAutocompleteState()
        caretUTF16Offset = 0
        pendingCaretUTF16Offset = 0
    }

    private func clearMessageActionState() {
        replyingToMessage = nil
        editingMessage = nil
        pendingDeleteMessage = nil
        reactionPickerMessageID = nil
        highlightedMessageID = nil
        pendingScrollToMessageID = nil
        highlightClearTask?.cancel()
        highlightClearTask = nil
    }

    private var effectiveMentionCandidates: [MumboMentionCandidate] {
        if !mentionCandidates.isEmpty {
            return mentionCandidates
        }
        let localLower = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var built: [MumboMentionCandidate] = []
        for p in channelParticipants where p.id.lowercased() != localLower {
            let label = socialPreferences[p.id]?.resolvedDisplayLabel(serverDisplayName: p.displayName) ?? p.displayName
            built.append(
                MumboMentionCandidate(
                    identity: p.id,
                    displayName: label,
                    alias: socialPreferences[p.id]?.note,
                    isAll: false,
                    isInActiveChannel: true,
                    isOnline: true,
                    hasAvatar: avatarVersionsByID[p.id] != nil,
                    avatarETag: avatarVersionsByID[p.id]
                )
            )
        }
        for p in presenceParticipants where p.identity.lowercased() != localLower {
            let label = socialPreferences[p.identity]?.resolvedDisplayLabel(serverDisplayName: p.displayName) ?? p.displayName
            built.append(
                MumboMentionCandidate(
                    identity: p.identity,
                    displayName: label,
                    alias: socialPreferences[p.identity]?.note,
                    isAll: false,
                    isInActiveChannel: p.channelID == channel.id,
                    isOnline: true,
                    hasAvatar: avatarVersionsByID[p.identity] != nil,
                    avatarETag: avatarVersionsByID[p.identity]
                )
            )
        }
        return built
    }

    private var filteredMentionCandidates: [MumboMentionCandidate] {
        guard let activeMentionQuery else { return [] }
        return MumboMentionParser.rankCandidates(
            effectiveMentionCandidates,
            query: activeMentionQuery.query,
            isDirectMessage: directMessageTarget != nil,
            allDisplayName: MumboMentionUIStyle.localizedAllTokenLabel
        )
    }

    private var isMentionPopoverVisible: Bool {
        isJoined && !isSending && activeMentionQuery != nil && !filteredMentionCandidates.isEmpty
    }

    private func refreshActiveMentionQuery(caret: Int) {
        guard isJoined && !isSending else {
            activeMentionQuery = nil
            return
        }
        guard let detected = MumboMentionParser.activeQuery(in: draftText, caretUTF16Offset: caret) else {
            activeMentionQuery = nil
            dismissedMentionToken = nil
            mentionSelectedIndex = 0
            return
        }
        if dismissedMentionToken == "@\(detected.query)" {
            activeMentionQuery = nil
            return
        }
        let previousQuery = activeMentionQuery?.query
        activeMentionQuery = detected
        if previousQuery != detected.query {
            mentionSelectedIndex = 0
        } else {
            mentionSelectedIndex = MumboMentionNavigation.clampedIndex(
                mentionSelectedIndex,
                count: filteredMentionCandidates.count
            )
        }
    }

    private func handleMentionKeyAction(_ action: MumboComposerKeyAction) {
        let candidates = filteredMentionCandidates
        guard isMentionPopoverVisible else { return }
        switch action {
        case .moveSelectionUp:
            mentionSelectedIndex = MumboMentionNavigation.moveIndex(
                current: mentionSelectedIndex,
                delta: -1,
                count: candidates.count
            )
        case .moveSelectionDown:
            mentionSelectedIndex = MumboMentionNavigation.moveIndex(
                current: mentionSelectedIndex,
                delta: 1,
                count: candidates.count
            )
        case .acceptCompletion:
            let idx = MumboMentionNavigation.clampedIndex(mentionSelectedIndex, count: candidates.count)
            if candidates.indices.contains(idx) {
                acceptMentionCandidate(candidates[idx])
            }
        case .dismissCompletion:
            if let q = activeMentionQuery {
                dismissedMentionToken = "@\(q.query)"
            }
            activeMentionQuery = nil
        case .submit, .insertNewline, .passThrough, .dismissFocus, .editLastMessage, .cancelEdit:
            break
        }
    }

    private func acceptMentionCandidate(_ candidate: MumboMentionCandidate) {
        guard let activeMentionQuery else { return }
        let replaced = MumboMentionParser.replaceActiveQuery(
            activeMentionQuery,
            in: draftText,
            with: candidate,
            insertTrailingSpace: true
        )
        draftText = replaced.text
        caretUTF16Offset = replaced.newCaretUTF16Offset
        pendingCaretUTF16Offset = replaced.newCaretUTF16Offset
        if !candidate.isAll {
            selectedMentionIdentities.append(candidate.identity)
        }
        self.activeMentionQuery = nil
        self.dismissedMentionToken = nil
        self.mentionSelectedIndex = 0
        self.isComposerFocused = true
    }

    private func resetMentionAutocompleteState() {
        activeMentionQuery = nil
        dismissedMentionToken = nil
        mentionSelectedIndex = 0
        selectedMentionIdentities = []
        pendingCaretUTF16Offset = nil
    }

    private func makeMentionDisplayNames(historySenderNames: [String: String]) -> [String: String] {
        var names: [String: String] = historySenderNames
        for p in presenceParticipants {
            let resolved = socialPreferences[p.identity]?.resolvedDisplayLabel(serverDisplayName: p.displayName) ?? p.displayName
            names[p.identity] = resolved
        }
        for p in channelParticipants {
            let resolved = socialPreferences[p.id]?.resolvedDisplayLabel(serverDisplayName: p.displayName) ?? p.displayName
            names[p.id] = resolved
        }
        for c in mentionCandidates where !c.isAll {
            names[c.identity] = c.displayName
        }
        return names
    }

    private func openMentionProfile(
        identity: String,
        messageID: UUID,
        historySenderNames: [String: String]
    ) {
        let isSelf = (identity.lowercased() == localIdentity?.lowercased())
        if let existing = channelParticipants.first(where: { $0.id.lowercased() == identity.lowercased() }) {
            inspectedMentionParticipant = existing
        } else if let present = presenceParticipants.first(where: { $0.identity.lowercased() == identity.lowercased() }) {
            let label = socialPreferences[present.identity]?.resolvedDisplayLabel(serverDisplayName: present.displayName) ?? present.displayName
            inspectedMentionParticipant = MumboParticipant(
                id: present.identity,
                displayName: label,
                channelID: present.channelID,
                isSelf: isSelf
            )
        } else {
            let fallbackName = historySenderNames[identity]
                ?? mentionCandidates.first(where: { $0.identity.lowercased() == identity.lowercased() })?.displayName
                ?? identity
            inspectedMentionParticipant = MumboParticipant(
                id: identity,
                displayName: fallbackName,
                channelID: channel.id,
                isSelf: isSelf
            )
        }
        inspectedMentionMessageID = messageID
    }

    private func mentionProfilePopoverBinding(for messageID: UUID) -> Binding<Bool> {
        Binding(
            get: { inspectedMentionMessageID == messageID && inspectedMentionParticipant != nil },
            set: { isPresented in
                if !isPresented && inspectedMentionMessageID == messageID {
                    inspectedMentionMessageID = nil
                    inspectedMentionParticipant = nil
                }
            }
        )
    }

    private func submit() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSubmit else { return }
        if let targetEdit = editingMessage,
           !MumboMessageQuickEditResolver.shouldSubmitEdit(draft: text, originalBody: targetEdit.body) {
            emitTypingChanged(false)
            cancelEditing()
            return
        }
        let isPM = (directMessageTarget != nil)
        let extracted = MumboMentionParser.extractMentions(
            from: text,
            selectedIdentities: selectedMentionIdentities,
            knownCandidates: effectiveMentionCandidates,
            isDirectMessage: isPM
        )
        isSending = true
        emitTypingChanged(false)
        let submitChannelID = channel.id
        let savedDraft = draftText
        let savedSelectedMentions = selectedMentionIdentities

        if let targetEdit = editingMessage {
            editingMessage = nil
            suppressTypingOnNextDraftChange = true
            draftText = ""
            resetMentionAutocompleteState()
            uploadNotice = nil
            Task {
                let updated: Bool
                if let onEditMessage {
                    updated = await onEditMessage(targetEdit, text, extracted.mentionIdentities, extracted.mentionAll)
                } else {
                    updated = false
                }
                if !updated && channel.id == submitChannelID {
                    editingMessage = targetEdit
                    suppressTypingOnNextDraftChange = true
                    draftText = savedDraft
                    selectedMentionIdentities = savedSelectedMentions
                    uploadNotice = String(localized: "Could not edit message. Please try again.")
                }
                isSending = false
            }
            return
        }

        let savedReplyTo = replyingToMessage
        let replyToID = savedReplyTo?.serverMessageID
        replyingToMessage = nil
        let savedItems = attachmentQueue.takeReadyItems()
        let attachments = savedItems.compactMap { $0.status.uploadedAttachment?.id }
        draftText = ""
        resetMentionAutocompleteState()
        uploadNotice = nil

        Task {
            let sent: Bool
            if let pmTarget = directMessageTarget {
                if let onSendDirectMessageWithReply {
                    sent = await onSendDirectMessageWithReply(pmTarget, text, attachments, extracted.mentionIdentities, replyToID)
                } else if let onSendDirectMessageWithMentions {
                    sent = await onSendDirectMessageWithMentions(pmTarget, text, attachments, extracted.mentionIdentities)
                } else if let onSendDirectMessage {
                    sent = await onSendDirectMessage(pmTarget, text, attachments)
                } else {
                    sent = false
                }
            } else if let onSendMessageWithReply {
                sent = await onSendMessageWithReply(text, attachments, extracted.mentionIdentities, extracted.mentionAll, replyToID)
            } else if let onSendMessageWithMentions {
                sent = await onSendMessageWithMentions(text, attachments, extracted.mentionIdentities, extracted.mentionAll)
            } else if let onSendMessageWithAttachments {
                sent = await onSendMessageWithAttachments(text, attachments)
            } else {
                sent = await onSendMessage(text)
            }
            if !sent && channel.id == submitChannelID {
                if draftText != savedDraft {
                    suppressTypingOnNextDraftChange = true
                }
                draftText = savedDraft
                selectedMentionIdentities = savedSelectedMentions
                replyingToMessage = savedReplyTo
                attachmentQueue.restoreItems(savedItems)
            }
            isSending = false
        }
    }

    private func handleSelectedFileURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let partitioned = MumboComposerLayout.partitionFileSelection(urls)
        if !partitioned.unsupported.isEmpty {
            uploadNotice = MumboComposerLayout.unsupportedFileNotice
        }
        if !partitioned.supported.isEmpty {
            enqueueFileURLs(partitioned.supported)
        }
    }

    private static var imageAndLivePhotoImporterTypes: [UTType] {
        var types: [UTType] = [.image, .quickTimeMovie, .mpeg4Movie]
        if let pvt = UTType(filenameExtension: MumboLivePhotoPairing.pvtExtension) {
            types.append(pvt)
        }
        return types
    }

    private func enqueueFileURLs(_ urls: [URL]) {
        guard onUploadImage != nil else { return }
        let remaining = attachmentQueue.remainingCapacity
        guard remaining > 0 else {
            uploadNotice = maxAttachmentNotice
            return
        }
        let partitioned = MumboLivePhotoPairing.partitionSelections(urls)
        let totalIncoming = partitioned.livePhotos.count + partitioned.stillURLs.count
        if totalIncoming > remaining {
            uploadNotice = maxAttachmentNotice
        }
        var budget = remaining
        let targetChannelID = channel.id

        for liveSelection in partitioned.livePhotos {
            guard budget > 0, let stillURL = liveSelection.stillURL else { continue }
            budget -= 1
            let companionVideoURL = liveSelection.videoURL
            let companionMIME = liveSelection.videoMIMEType
            let filename = liveSelection.filename
            Task { @MainActor in
                let result: (still: Data?, video: Data?) = await Task.detached(priority: .userInitiated) {
                    let didAccessStill = stillURL.startAccessingSecurityScopedResource()
                    defer { if didAccessStill { stillURL.stopAccessingSecurityScopedResource() } }
                    let stillData = try? Data(contentsOf: stillURL)
                    var videoData: Data?
                    if let companionVideoURL {
                        let didAccessVideo = companionVideoURL.startAccessingSecurityScopedResource()
                        defer { if didAccessVideo { companionVideoURL.stopAccessingSecurityScopedResource() } }
                        videoData = try? Data(contentsOf: companionVideoURL)
                    }
                    return (stillData, videoData)
                }.value
                guard channel.id == targetChannelID else { return }
                guard let stillData = result.still else {
                    uploadNotice = "Could not read image file."
                    return
                }
                enqueueAndUploadImage(
                    data: stillData,
                    filename: filename,
                    liveVideoData: result.video,
                    liveVideoMIMEType: companionMIME
                )
            }
        }

        for url in partitioned.stillURLs {
            guard budget > 0 else { break }
            budget -= 1
            Task { @MainActor in
                let data: Data? = await Task.detached(priority: .userInitiated) {
                    let didAccess = url.startAccessingSecurityScopedResource()
                    defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                    return try? Data(contentsOf: url)
                }.value
                guard channel.id == targetChannelID else { return }
                guard let data else {
                    uploadNotice = "Could not read image file."
                    return
                }
                enqueueAndUploadImage(data: data, filename: url.lastPathComponent)
            }
        }
    }

    #if os(iOS)
    private func ingestPhotoPickerItems(_ items: [PhotosPickerItem]) {
        guard onUploadImage != nil else { return }
        let remaining = attachmentQueue.remainingCapacity
        guard remaining > 0 else {
            uploadNotice = maxAttachmentNotice
            return
        }
        if items.count > remaining {
            uploadNotice = maxAttachmentNotice
        }
        let targetChannelID = channel.id
        for item in items.prefix(remaining) {
            let isLive = item.supportedContentTypes.contains { $0.conforms(to: .livePhoto) }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            let filename = "photo.\(ext)"
            Task { @MainActor in
                if isLive, let livePhoto = try? await item.loadTransferable(type: PHLivePhoto.self) {
                    let extracted = await Self.extractLivePhotoResources(livePhoto)
                    guard channel.id == targetChannelID else { return }
                    if let stillData = extracted.stillData {
                        enqueueAndUploadImage(
                            data: stillData,
                            filename: extracted.stillFilename ?? "live-photo.heic",
                            liveVideoData: extracted.videoData,
                            liveVideoMIMEType: extracted.videoMIMEType
                        )
                        return
                    }
                }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        if channel.id == targetChannelID {
                            uploadNotice = "Could not load selected photo."
                        }
                        return
                    }
                    guard channel.id == targetChannelID else { return }
                    enqueueAndUploadImage(data: data, filename: filename)
                } catch {
                    if channel.id == targetChannelID {
                        uploadNotice = "Could not load selected photo."
                    }
                }
            }
        }
    }

    private static func extractLivePhotoResources(
        _ livePhoto: PHLivePhoto
    ) async -> (stillData: Data?, stillFilename: String?, videoData: Data?, videoMIMEType: String) {
        let resources = PHAssetResource.assetResources(for: livePhoto)
        let stillResource = resources.first { $0.type == .photo || $0.type == .fullSizePhoto }
        let videoResource = resources.first { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }
        let manager = PHAssetResourceManager.default()

        func loadData(for resource: PHAssetResource?) async -> Data? {
            guard let resource else { return nil }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            return await withCheckedContinuation { continuation in
                var buffer = Data()
                manager.requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        buffer.append(chunk)
                    },
                    completionHandler: { error in
                        if error != nil || buffer.isEmpty {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(returning: buffer)
                        }
                    }
                )
            }
        }

        async let stillTask = loadData(for: stillResource)
        async let videoTask = loadData(for: videoResource)
        let (stillData, videoData) = await (stillTask, videoTask)
        let videoMIME: String
        if let orig = videoResource?.originalFilename.lowercased(), orig.hasSuffix(".mp4") {
            videoMIME = "video/mp4"
        } else {
            videoMIME = "video/quicktime"
        }
        return (stillData, stillResource?.originalFilename, videoData, videoMIME)
    }
    #endif

    private func enqueueAndUploadImage(
        data: Data,
        filename: String,
        liveVideoData: Data? = nil,
        liveVideoMIMEType: String = "video/quicktime"
    ) {
        guard onUploadImage != nil else { return }
        let isLivePhoto = (liveVideoData?.isEmpty == false) && !(directMessageTarget == nil && isChannelE2EE)
        guard let item = attachmentQueue.enqueue(
            channelID: channel.id,
            filename: filename,
            sourceData: data,
            isLivePhoto: isLivePhoto
        ) else {
            uploadNotice = maxAttachmentNotice
            return
        }
        if uploadNotice == "No image in clipboard." || uploadNotice == "Could not read image file." {
            uploadNotice = nil
        }
        startUploadTask(
            for: item,
            data: data,
            liveVideoData: liveVideoData,
            liveVideoMIMEType: liveVideoMIMEType
        )
    }

    private func retryAttachment(localID: UUID) {
        guard onUploadImage != nil,
              let item = attachmentQueue.beginRetry(localID: localID, channelID: channel.id),
              let data = item.sourceData else {
            return
        }
        startUploadTask(for: item, data: data)
    }

    private func cancelAndRemoveAttachment(localID: UUID) {
        activeUploadTasks[localID]?.cancel()
        activeUploadTasks.removeValue(forKey: localID)
        attachmentQueue.remove(localID: localID)
        if !attachmentQueue.isFull && uploadNotice == maxAttachmentNotice {
            uploadNotice = nil
        }
    }

    private func startUploadTask(
        for item: PendingAttachmentQueueItem,
        data: Data,
        liveVideoData: Data? = nil,
        liveVideoMIMEType: String = "video/quicktime"
    ) {
        guard let onUploadImage else { return }
        activeUploadTasks[item.localID]?.cancel()
        let localID = item.localID
        let targetChannelID = item.channelID
        let filename = item.filename
        let recipientID = directMessageTarget?.identity
        let channelIsE2EE = (recipientID == nil) && isChannelE2EE
        let liveVideoUploader = onUploadLivePhotoVideo
        let hdrImageUploader = onUploadImageHDR

        let task = Task { @MainActor in
            defer { activeUploadTasks.removeValue(forKey: localID) }
            do {
                let compressed = try await MumboImageCompressor.compressOffMainThread(
                    data: data,
                    filename: filename,
                    preserveHDRGainMap: !channelIsE2EE
                )
                guard !Task.isCancelled else { return }
                let preview = MumboImageCompressor.decodePlatformImage(from: compressed.data)
                guard attachmentQueue.markUploading(
                    localID: localID,
                    channelID: targetChannelID,
                    filename: compressed.filename,
                    preview: preview
                ) else {
                    return
                }
                var uploaded: MumboAttachment
                if let hdrImageUploader {
                    uploaded = try await hdrImageUploader(
                        compressed.data,
                        compressed.mimeType,
                        compressed.filename,
                        recipientID,
                        compressed.isHDR
                    )
                } else {
                    uploaded = try await onUploadImage(
                        compressed.data,
                        compressed.mimeType,
                        compressed.filename,
                        recipientID
                    )
                }
                guard !Task.isCancelled else { return }

                if let liveVideoData, !liveVideoData.isEmpty {
                    if channelIsE2EE {
                        if channel.id == targetChannelID {
                            uploadNotice = String(localized: "Live Photo video skipped in end-to-end encrypted channel; still image uploaded.")
                        }
                    } else if let liveVideoUploader {
                        do {
                            let sanitized = try await MumboLivePhotoVideoSanitizer.sanitizeOffMainThread(
                                data: liveVideoData,
                                mimeType: liveVideoMIMEType
                            )
                            guard !Task.isCancelled else { return }
                            uploaded = try await liveVideoUploader(
                                uploaded.id,
                                sanitized.data,
                                sanitized.mimeType
                            )
                        } catch is CancellationError {
                            return
                        } catch {
                            if channel.id == targetChannelID {
                                uploadNotice = String(localized: "Could not upload Live Photo video; still image uploaded.")
                            }
                        }
                    }
                }

                guard !Task.isCancelled else { return }
                attachmentQueue.markUploaded(
                    localID: localID,
                    channelID: targetChannelID,
                    attachment: uploaded,
                    preview: preview
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                attachmentQueue.markFailed(
                    localID: localID,
                    channelID: targetChannelID,
                    errorMessage: error.localizedDescription
                )
            }
        }
        activeUploadTasks[localID] = task
    }

    private func handlePastedImages(_ images: [MumboPastedImage], totalCount: Int) {
        guard onUploadImage != nil, isJoined, !isSending else { return }
        if images.isEmpty || totalCount > images.count {
            uploadNotice = maxAttachmentNotice
        }
        for image in images {
            enqueueAndUploadImage(data: image.data, filename: image.filename)
        }
    }

    private func handlePastedImageURLs(_ urls: [URL], totalCount: Int) {
        guard onUploadImage != nil, isJoined, !isSending else { return }
        if urls.isEmpty || totalCount > urls.count {
            uploadNotice = maxAttachmentNotice
            if urls.isEmpty { return }
        }
        enqueueFileURLs(urls)
    }

    #if os(macOS)
    private func handlePasteProviders(_ providers: [NSItemProvider]) {
        guard onUploadImage != nil, isJoined, !isSending else { return }
        guard !attachmentQueue.isFull else {
            uploadNotice = maxAttachmentNotice
            return
        }
        let targetChannelID = channel.id
        var remaining = attachmentQueue.remainingCapacity
        for provider in providers {
            if let preferredUTI = MumboPasteInspector.preferredImageTypeIdentifier(for: provider) {
                guard remaining > 0 else {
                    uploadNotice = maxAttachmentNotice
                    break
                }
                remaining -= 1
                let info = MumboPasteInspector.filenameAndMIME(forUTI: preferredUTI)
                provider.loadDataRepresentation(forTypeIdentifier: preferredUTI) { data, _ in
                    guard let data, !data.isEmpty else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: info.filename)
                    }
                }
            } else if MumboPasteInspector.isFileURLProvider(provider) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url, MumboPasteInspector.isImageFileURL(url) else {
                        return
                    }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueFileURLs([url])
                    }
                }
            }
        }
    }
    #endif

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard onUploadImage != nil else { return false }
        let remaining = attachmentQueue.remainingCapacity
        guard remaining > 0 else {
            uploadNotice = maxAttachmentNotice
            return false
        }
        let targetChannelID = channel.id
        var accepted = false
        var acceptedCount = 0
        for provider in providers {
            if let preferredUTI = MumboPasteInspector.preferredImageTypeIdentifier(for: provider) {
                accepted = true
                if acceptedCount >= remaining {
                    uploadNotice = maxAttachmentNotice
                    continue
                }
                acceptedCount += 1
                let info = MumboPasteInspector.filenameAndMIME(forUTI: preferredUTI)
                let filename = info.filename.replacingOccurrences(of: "pasted-image.", with: "dropped-image.")
                provider.loadDataRepresentation(forTypeIdentifier: preferredUTI) { data, _ in
                    guard let data, !data.isEmpty else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: filename)
                    }
                }
            } else if MumboPasteInspector.isFileURLProvider(provider) {
                accepted = true
                if acceptedCount >= remaining {
                    uploadNotice = maxAttachmentNotice
                    continue
                }
                acceptedCount += 1
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url,
                          MumboPasteInspector.isImageFileURL(url)
                            || MumboLivePhotoPairing.isLivePhotoBundleURL(url)
                            || MumboLivePhotoPairing.isCompanionVideoURL(url) else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueFileURLs([url])
                    }
                }
            }
        }
        return accepted
    }
}

#if os(iOS)
private final class PreviewExporterHolder: ObservableObject {
    private var activeExporter: MumboPreviewFileExporter?

    func beginNewSessionExporter() -> MumboPreviewFileExporter {
        activeExporter?.cleanup()
        let exporter = MumboPreviewFileExporter(
            registerTerminationObserver: true,
            cleanupOnDeinit: true
        )
        activeExporter = exporter
        return exporter
    }

    func cleanupAndReset() {
        activeExporter?.cleanup()
        activeExporter = nil
    }

    deinit {
        activeExporter?.cleanup()
    }
}
#endif

private struct ChatGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isElevated: Bool

    private var elevatedBackingColor: Color {
        colorScheme == .light
            ? Color.white.opacity(0.72)
            : Color(red: 54.0 / 255.0, green: 54.0 / 255.0, blue: 58.0 / 255.0).opacity(0.78)
    }

    private var elevatedGlassTint: Color {
        colorScheme == .light
            ? Color.white.opacity(0.45)
            : Color(red: 44.0 / 255.0, green: 44.0 / 255.0, blue: 46.0 / 255.0).opacity(0.55)
    }

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if isElevated {
                content
                    .background(elevatedBackingColor, in: Capsule())
                    .glassEffect(.regular.tint(elevatedGlassTint).interactive(), in: Capsule())
                    .modifier(
                        ConditionalShadowModifier(
                            color: colorScheme == .light ? .black.opacity(0.12) : nil,
                            radius: 8,
                            y: 3
                        )
                    )
            } else {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .modifier(
                        ConditionalShadowModifier(
                            color: colorScheme == .light ? .black.opacity(0.06) : nil,
                            radius: 4,
                            y: 1
                        )
                    )
            }
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(isElevated ? elevatedBackingColor : .clear, in: Capsule())
            .background(.ultraThinMaterial, in: Capsule())
            .modifier(
                ConditionalShadowModifier(
                    color: colorScheme == .light ? .black.opacity(isElevated ? 0.12 : 0.05) : nil,
                    radius: isElevated ? 7 : 3,
                    y: isElevated ? 2 : 1
                )
            )
    }
}

private struct IMessageEntranceModifier: ViewModifier {
    let isOutgoing: Bool
    let shouldAnimate: Bool
    let reduceMotion: Bool

    @State private var isRevealed: Bool = false

    func body(content: Content) -> some View {
        let initialOffset = IMessageMotionTokens.entranceOffset(
            isOutgoing: isOutgoing,
            reduceMotion: reduceMotion
        )
        let initialScale = IMessageMotionTokens.entranceScale(
            isOutgoing: isOutgoing,
            reduceMotion: reduceMotion
        )

        content
            .opacity(shouldAnimate && !isRevealed ? 0 : 1)
            .scaleEffect(
                shouldAnimate && !isRevealed ? initialScale : 1.0,
                anchor: isOutgoing ? .bottomTrailing : .bottomLeading
            )
            .offset(
                x: shouldAnimate && !isRevealed ? initialOffset.width : 0,
                y: shouldAnimate && !isRevealed ? initialOffset.height : 0
            )
            .onAppear {
                guard shouldAnimate, !isRevealed else { return }
                withAnimation(
                    IMessageMotionTokens.messageEntranceAnimation(
                        isOutgoing: isOutgoing,
                        reduceMotion: reduceMotion
                    )
                ) {
                    isRevealed = true
                }
            }
    }
}

private struct ChatBubbleGlassModifier: ViewModifier {
    enum Style {
        case outgoing
        case incoming
        case friend
        case directMessage
        case mentionedSelf
        case mentionedAll
        case failed
    }

    @Environment(\.colorScheme) private var colorScheme
    let style: Style
    let position: IMessageBubblePosition
    let side: IMessageBubbleSide
    let showsTail: Bool
    let layoutDirection: LayoutDirection

    func body(content: Content) -> some View {
        let shape = IMessageBubbleShape(
            position: position,
            side: side,
            showsTail: showsTail,
            layoutDirection: layoutDirection
        )
        if style == .outgoing {
            content
                .background {
                    shape.fill(outgoingBlueGradient)
                }
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
                .modifier(ConditionalShadowModifier(color: shadowColor, radius: shadowRadius, y: shadowYOffset))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, macOS 26.0, *) {
                content
                    .background {
                        if let wash = semanticTintWash {
                            shape.fill(wash)
                        }
                    }
                    .glassEffect(liquidGlassSpec, in: shape)
                    .overlay(alignment: .leading) {
                        if style == .mentionedSelf || style == .mentionedAll {
                            MumboMentionAccentBarOverlay(
                                side: side,
                                showsTail: showsTail,
                                layoutDirection: layoutDirection
                            )
                        }
                    }
                    .overlay(
                        shape.strokeBorder(borderColor, lineWidth: borderWidth)
                    )
                    .modifier(
                        ConditionalShadowModifier(
                            color: shadowColor,
                            radius: shadowRadius,
                            y: shadowYOffset
                        )
                    )
            } else {
                fallbackBody(content, shape: shape)
            }
            #else
            fallbackBody(content, shape: shape)
            #endif
        }
    }

    private var outgoingBlueGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.08, green: 0.54, blue: 1.0),
                Color(red: 0.02, green: 0.44, blue: 0.96)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var semanticTintWash: Color? {
        switch style {
        case .outgoing, .incoming:
            return nil
        case .friend:
            return Color.pink.opacity(colorScheme == .light ? 0.14 : 0.22)
        case .directMessage:
            return Color.purple.opacity(colorScheme == .light ? 0.14 : 0.22)
        case .mentionedSelf, .mentionedAll:
            return MumboMentionPalette.highlightWash(for: colorScheme)
        case .failed:
            return Color.red.opacity(colorScheme == .light ? 0.12 : 0.20)
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, macOS 26.0, *)
    private var liquidGlassSpec: Glass {
        switch style {
        case .outgoing:
            return .regular.tint(Color.blue.opacity(0.90))
        case .incoming:
            return .regular.tint(colorScheme == .light ? Color.black.opacity(0.03) : Color.white.opacity(0.06))
        case .friend:
            return .regular.tint(Color.pink.opacity(colorScheme == .light ? 0.18 : 0.24))
        case .directMessage:
            return .regular.tint(Color.purple.opacity(colorScheme == .light ? 0.18 : 0.24))
        case .mentionedSelf, .mentionedAll:
            return .regular.tint(MumboMentionPalette.highlightWash(for: colorScheme))
        case .failed:
            return .regular.tint(Color.red.opacity(colorScheme == .light ? 0.16 : 0.24))
        }
    }
    #endif

    private func fallbackBody(_ content: Content, shape: IMessageBubbleShape) -> some View {
        content
            .background {
                fallbackBackground
                    .clipShape(shape)
            }
            .overlay(alignment: .leading) {
                if style == .mentionedSelf || style == .mentionedAll {
                    MumboMentionAccentBarOverlay(
                        side: side,
                        showsTail: showsTail,
                        layoutDirection: layoutDirection
                    )
                }
            }
            .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
            .modifier(ConditionalShadowModifier(color: shadowColor, radius: shadowRadius, y: shadowYOffset))
    }

    @ViewBuilder
    private var fallbackBackground: some View {
        switch style {
        case .outgoing:
            outgoingBlueGradient
        case .incoming:
            Rectangle().fill(.regularMaterial)
                .overlay(colorScheme == .light ? Color.black.opacity(0.04) : Color.white.opacity(0.05))
        case .friend:
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Color.pink.opacity(colorScheme == .light ? 0.13 : 0.20))
        case .directMessage:
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Color.purple.opacity(colorScheme == .light ? 0.14 : 0.22))
        case .mentionedSelf, .mentionedAll:
            Rectangle().fill(.regularMaterial)
                .overlay(MumboMentionPalette.highlightWash(for: colorScheme))
        case .failed:
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Color.red.opacity(colorScheme == .light ? 0.12 : 0.20))
        }
    }

    private var borderColor: Color {
        switch style {
        case .outgoing:
            return Color.white.opacity(0.20)
        case .incoming:
            return colorScheme == .light ? Color.black.opacity(0.07) : Color.white.opacity(0.12)
        case .friend:
            return Color.pink.opacity(0.36)
        case .directMessage:
            return Color.purple.opacity(0.42)
        case .mentionedSelf, .mentionedAll:
            return MumboMentionPalette.highlightBorder(for: colorScheme)
        case .failed:
            return Color.red.opacity(0.48)
        }
    }

    private var borderWidth: CGFloat {
        style == .outgoing ? 0.5 : 1
    }

    private var shadowColor: Color? {
        if style == .outgoing {
            return Color.blue.opacity(colorScheme == .light ? 0.26 : 0.22)
        }
        return colorScheme == .light ? Color.black.opacity(0.06) : nil
    }

    private var shadowRadius: CGFloat {
        style == .outgoing ? 7 : 4
    }

    private var shadowYOffset: CGFloat {
        style == .outgoing ? 2 : 1
    }
}

private struct ChatCircularGlassButtonModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Circle())
                .modifier(
                    ConditionalShadowModifier(
                        color: colorScheme == .light ? .black.opacity(0.08) : nil,
                        radius: 5,
                        y: 2
                    )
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
            .background(.regularMaterial, in: Circle())
            .overlay(
                Circle()
                    .strokeBorder(
                        colorScheme == .light ? Color.black.opacity(0.09) : Color.white.opacity(0.14),
                        lineWidth: 1
                    )
            )
            .modifier(
                ConditionalShadowModifier(
                    color: colorScheme == .light ? .black.opacity(0.07) : nil,
                    radius: 4,
                    y: 1
                )
            )
    }
}

private struct ChatComposerFieldGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isFocused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MumboChatStyle.composerFieldCornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: shape)
                .overlay(
                    shape.strokeBorder(
                        isFocused ? Color.accentColor.opacity(0.55) : Color.clear,
                        lineWidth: isFocused ? 1.5 : 0
                    )
                )
                .modifier(
                    ConditionalShadowModifier(
                        color: colorScheme == .light ? .black.opacity(0.07) : nil,
                        radius: 6,
                        y: 2
                    )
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
                    isFocused
                        ? Color.accentColor.opacity(0.55)
                        : (colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.14)),
                    lineWidth: isFocused ? 1.5 : 1
                )
            )
            .modifier(
                ConditionalShadowModifier(
                    color: colorScheme == .light ? .black.opacity(0.06) : nil,
                    radius: 5,
                    y: 2
                )
            )
    }
}

private struct ChatSendButtonModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.54, blue: 1.0),
                            Color(red: 0.02, green: 0.44, blue: 0.96)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: Circle()
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.75)
                )
                .shadow(color: Color.blue.opacity(0.32), radius: 6, y: 2)
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, macOS 26.0, *) {
                content
                    .glassEffect(.regular, in: Circle())
                    .shadow(
                        color: colorScheme == .light ? .black.opacity(0.06) : .clear,
                        radius: 4,
                        y: 2
                    )
            } else {
                fallbackDisabledBody(content)
            }
            #else
            fallbackDisabledBody(content)
            #endif
        }
    }

    private func fallbackDisabledBody(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Circle())
            .overlay(
                Circle()
                    .strokeBorder(
                        colorScheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.12),
                        lineWidth: 1
                    )
            )
    }
}

private struct BottomAnchorOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct ComposerTopOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

#if os(macOS)
private struct StickyGroupFrame: Equatable {
    let minY: Double
    let maxY: Double
    let headerHeight: Double
}

private struct StickyGroupFrameKey: PreferenceKey {
    static var defaultValue: [String: StickyGroupFrame] = [:]
    static func reduce(value: inout [String: StickyGroupFrame], nextValue: () -> [String: StickyGroupFrame]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct StickyGroupHeaderHeightKey: PreferenceKey {
    static var defaultValue: [String: Double] = [:]
    static func reduce(value: inout [String: Double], nextValue: () -> [String: Double]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct StickyHeaderTopInsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
#endif

/// Non-publishing interaction & geometry store keeping high-frequency scroll/hover
/// tracking completely off SwiftUI's render graph to guarantee 60/120fps scrolling.
@MainActor
private final class ChatTimelineInteractionStore: ObservableObject {
    var scrollViewportHeight: CGFloat = 0
    var scrollBottomSafeAreaInset: CGFloat = 0
    var lastBottomAnchorY: CGFloat = 0
    var composerTopY: CGFloat = 0
    var lastScrollDistanceFromBottom: CGFloat = 0
    var isProgrammaticBottomJumpActive: Bool = false
    var programmaticJumpLastDistance: CGFloat = 0
    private var programmaticJumpClearTask: Task<Void, Never>?
    #if os(macOS)
    var stickyHeaderTopInset: Double = 0
    var stickyHeaderHeights: [String: Double] = [:]
    var stickyGroupFrames: [String: StickyGroupFrame] = [:]
    #endif
    var activeDragSwipeAllowed: Bool? = nil
    var isTrackpadSwipeActive: Bool = false
    var isDraggingPhotoStack: Bool = false
    var hoveredPhotoStackIDs: Set<UUID> = []
    var hoveredBubbleIDs: Set<UUID> = []

    func beginProgrammaticBottomJump(
        fromDistance distance: CGFloat,
        onTimeout: @escaping @MainActor () -> Void
    ) {
        programmaticJumpClearTask?.cancel()
        isProgrammaticBottomJumpActive = true
        programmaticJumpLastDistance = max(0, distance)
        programmaticJumpClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, let self, self.isProgrammaticBottomJumpActive else { return }
            self.clearProgrammaticBottomJump()
            onTimeout()
        }
    }

    func clearProgrammaticBottomJump() {
        programmaticJumpClearTask?.cancel()
        programmaticJumpClearTask = nil
        isProgrammaticBottomJumpActive = false
        programmaticJumpLastDistance = 0
    }

    func setPhotoStackHovered(_ id: UUID, _ hovered: Bool) {
        if hovered {
            hoveredPhotoStackIDs.insert(id)
        } else {
            hoveredPhotoStackIDs.remove(id)
        }
    }

    func setBubbleHovered(_ id: UUID, _ hovered: Bool) {
        if hovered {
            hoveredBubbleIDs.insert(id)
        } else {
            hoveredBubbleIDs.remove(id)
        }
    }

    func canStartTimelineSwipe() -> Bool {
        !isDraggingPhotoStack && hoveredPhotoStackIDs.isEmpty && hoveredBubbleIDs.isEmpty
    }

    func resetForConversationChange() {
        clearProgrammaticBottomJump()
        lastScrollDistanceFromBottom = 0
        lastBottomAnchorY = 0
        activeDragSwipeAllowed = nil
        isTrackpadSwipeActive = false
        isDraggingPhotoStack = false
        hoveredPhotoStackIDs.removeAll()
        hoveredBubbleIDs.removeAll()
        #if os(macOS)
        stickyHeaderHeights.removeAll()
        stickyGroupFrames.removeAll()
        #endif
    }
}

#if os(macOS)
/// Zero-hit-test AppKit scroll-wheel monitor translating two-finger horizontal trackpad
/// swipes into smooth left-pull message timestamp reveals with automatic spring snap-back.
private struct TrackpadHorizontalSwipeOverlay: NSViewRepresentable {
    @Binding var swipeOffset: CGFloat
    let reduceMotion: Bool
    let canStartSwipe: () -> Bool
    let onTrackingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            swipeOffset: $swipeOffset,
            reduceMotion: reduceMotion,
            canStartSwipe: canStartSwipe,
            onTrackingChanged: onTrackingChanged
        )
    }

    func makeNSView(context: Context) -> PassthroughNSView {
        let view = PassthroughNSView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: PassthroughNSView, context: Context) {
        context.coordinator.swipeOffset = $swipeOffset
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.canStartSwipe = canStartSwipe
        context.coordinator.onTrackingChanged = onTrackingChanged
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: PassthroughNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class PassthroughNSView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var swipeOffset: Binding<CGFloat>
        var reduceMotion: Bool
        var canStartSwipe: () -> Bool
        var onTrackingChanged: (Bool) -> Void
        private weak var hostView: NSView?
        private var monitor: Any?
        private var snapBackWorkItem: DispatchWorkItem?
        private var isTrackingHorizontalSwipe = false
        private var gestureSwipeAllowed: Bool? = nil

        init(
            swipeOffset: Binding<CGFloat>,
            reduceMotion: Bool,
            canStartSwipe: @escaping () -> Bool,
            onTrackingChanged: @escaping (Bool) -> Void
        ) {
            self.swipeOffset = swipeOffset
            self.reduceMotion = reduceMotion
            self.canStartSwipe = canStartSwipe
            self.onTrackingChanged = onTrackingChanged
        }

        deinit {
            detach()
        }

        func attach(to view: NSView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return self.handleScrollWheel(event)
            }
        }

        func detach() {
            snapBackWorkItem?.cancel()
            snapBackWorkItem = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            hostView = nil
        }

        private func handleScrollWheel(_ event: NSEvent) -> NSEvent? {
            guard event.hasPreciseScrollingDeltas,
                  let hostView,
                  let window = hostView.window,
                  event.window === window else {
                return event
            }
            let localPoint = hostView.convert(event.locationInWindow, from: nil)
            guard hostView.bounds.contains(localPoint) else {
                return event
            }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let phase = event.phase
            let momentum = event.momentumPhase

            if phase == .ended || phase == .cancelled || momentum == .ended || momentum == .cancelled {
                gestureSwipeAllowed = nil
                if isTrackingHorizontalSwipe || swipeOffset.wrappedValue != 0 {
                    isTrackingHorizontalSwipe = false
                    onTrackingChanged(false)
                    snapBack()
                }
                return event
            }

            // Ignore momentum after user lifts fingers so timestamps snap straight back.
            if momentum != [] {
                return event
            }

            if phase == .began || gestureSwipeAllowed == nil {
                let hitView = window.contentView?.hitTest(event.locationInWindow)
                let startedOverTextView = hitView is NSTextView
                gestureSwipeAllowed = !startedOverTextView && canStartSwipe()
            }

            // Keep start-point eligibility latched for the entire gesture so sliding an image
            // or bubble underneath a stationary pointer never cancels the swipe mid-flight.
            guard gestureSwipeAllowed == true else {
                return event
            }

            let horizontalDominates = abs(dx) > abs(dy) * 1.25 && abs(dx) > 0.2
            if !isTrackingHorizontalSwipe {
                guard horizontalDominates && dx < 0 else {
                    return event
                }
                isTrackingHorizontalSwipe = true
                onTrackingChanged(true)
            }

            let maxReveal = IMessageBubbleMetrics.swipeTimestampRevealMax
            let next = min(0, max(-maxReveal, swipeOffset.wrappedValue + dx * 0.72))
            swipeOffset.wrappedValue = next

            // Safety snap-back timer for trackpad events missing an explicit `.ended` phase.
            snapBackWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.isTrackingHorizontalSwipe = false
                self.gestureSwipeAllowed = nil
                self.onTrackingChanged(false)
                self.snapBack()
            }
            snapBackWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)

            if next < 0 || dx < 0 {
                return nil
            }
            return event
        }

        private func snapBack() {
            snapBackWorkItem?.cancel()
            snapBackWorkItem = nil
            withAnimation(IMessageMotionTokens.swipeSnapBackAnimation(reduceMotion: reduceMotion)) {
                swipeOffset.wrappedValue = 0
            }
        }
    }
}

/// Full-circle 36×36 clickable macOS composer `+` button presenting a native `NSMenu`
/// directly above the circular glass button without shrinking the hit area to the glyph.
private struct MacComposerPlusMenuButton: NSViewRepresentable {
    let isJoined: Bool
    let isLiveActive: Bool
    let canShareScreen: Bool
    let canUseCamera: Bool
    let isScreenShareEnabled: Bool
    let isCameraEnabled: Bool
    let canAttach: Bool
    let hasUploadImage: Bool
    let streamCount: Int
    let onOpenGoLive: (() -> Void)?
    let onToggleScreenShare: (() -> Void)?
    let onOpenWHIP: (() -> Void)?
    let onToggleCamera: (() -> Void)?
    let onSendImage: () -> Void
    let onSendFile: () -> Void
    let onOpenStreamsPanel: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: MumboChatStyle.composerPlusButtonSize, height: MumboChatStyle.composerPlusButtonSize))
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.title = ""
        button.imagePosition = .imageOnly
        button.target = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        button.setAccessibilityLabel("Add")
        updateAppearance(of: button)
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.parent = self
        updateAppearance(of: nsView)
    }

    private func updateAppearance(of button: NSButton) {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image
        button.contentTintColor = isLiveActive
            ? NSColor.systemRed
            : (isJoined ? NSColor.labelColor : NSColor.secondaryLabelColor)
    }

    final class Coordinator: NSObject {
        var parent: MacComposerPlusMenuButton
        private var menuActions: [() -> Void] = []

        init(parent: MacComposerPlusMenuButton) {
            self.parent = parent
        }

        @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menuActions = []

            func addItem(title: String, systemImage: String, enabled: Bool, action: @escaping () -> Void) {
                let idx = menuActions.count
                menuActions.append(action)
                let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = idx
                item.isEnabled = enabled
                item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
                menu.addItem(item)
            }

            if let onOpenGoLive = parent.onOpenGoLive {
                addItem(
                    title: parent.isLiveActive ? "Live" : "Go Live",
                    systemImage: "dot.radiowaves.left.and.right",
                    enabled: parent.isJoined,
                    action: onOpenGoLive
                )
            }
            if let onToggleScreenShare = parent.onToggleScreenShare {
                addItem(
                    title: parent.isScreenShareEnabled ? "Stop Share" : "Share Screen",
                    systemImage: parent.isScreenShareEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle",
                    enabled: parent.isJoined && (parent.canShareScreen || parent.isScreenShareEnabled),
                    action: onToggleScreenShare
                )
            }
            if let onOpenWHIP = parent.onOpenWHIP {
                addItem(
                    title: "WHIP Stream",
                    systemImage: "antenna.radiowaves.left.and.right",
                    enabled: parent.isJoined,
                    action: onOpenWHIP
                )
            }
            if let onToggleCamera = parent.onToggleCamera {
                addItem(
                    title: parent.isCameraEnabled ? "Cam Off" : "Camera",
                    systemImage: parent.isCameraEnabled ? "video.fill" : "video.slash",
                    enabled: parent.isJoined && (parent.canUseCamera || parent.isCameraEnabled),
                    action: onToggleCamera
                )
            }
            if parent.hasUploadImage {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                addItem(
                    title: "Send Image",
                    systemImage: "photo.badge.plus",
                    enabled: parent.canAttach,
                    action: parent.onSendImage
                )
                addItem(
                    title: "Send File",
                    systemImage: "paperclip",
                    enabled: parent.canAttach,
                    action: parent.onSendFile
                )
            }
            if let onOpenStreamsPanel = parent.onOpenStreamsPanel {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                addItem(
                    title: parent.streamCount > 0 ? "Streams (\(parent.streamCount))" : "Streams",
                    systemImage: "arrow.up.arrow.down.circle",
                    enabled: parent.isJoined,
                    action: onOpenStreamsPanel
                )
            }

            let origin = NSPoint(x: 0, y: sender.bounds.height + 6)
            menu.popUp(positioning: nil, at: origin, in: sender)
        }

        @objc private func handleMenuItem(_ sender: NSMenuItem) {
            let idx = sender.tag
            guard menuActions.indices.contains(idx) else { return }
            menuActions[idx]()
        }
    }
}
#endif

// MARK: - Memoized Timeline Grouping & Read-Receipt Computation (#637)

/// Bounded LRU memoizer for `MessagesView`'s expensive per-body derivations:
/// `MumboMessageGrouper.group`, time separator IDs, `historySenderNames`,
/// `watermarkReadersByMessage`, and per-group `IMessageBubblePosition` arrays.
///
/// Intentionally NOT an `ObservableObject` so reading/updating inside `body`
/// never triggers SwiftUI "Publishing changes from within view updates" warnings.
@MainActor
public final class MumboMessageTimelineMemoizer {
    public struct Snapshot {
        public let timeline: [MumboMessageTimelineItem]
        public let separatorIDs: Set<String>
        public let historySenderNames: [String: String]
        public let watermarksByMessageID: [String: [MumboMessageReader]]
        public let positionsByGroupID: [String: [IMessageBubblePosition]]
    }

    private struct Inputs: Equatable {
        let messages: [MumboChatMessage]
        let cursors: [MumboReadCursor]
        let excludingIdentity: String?
        let socialPreferences: [String: ParticipantSocialPreference]
        let presenceParticipants: [PresenceParticipant]
        let channelParticipants: [MumboParticipant]
        let calendar: Calendar
    }

    private struct Entry {
        let inputs: Inputs
        let snapshot: Snapshot
    }

    public static let defaultCapacity = 16
    public let capacity: Int
    private var entries: [Entry] = []
    public private(set) var hits: Int = 0
    public private(set) var misses: Int = 0
    public private(set) var evictions: Int = 0
    private var memoryWarningObserver: NSObjectProtocol?

    public var count: Int { entries.count }

    public init(capacity: Int = MumboMessageTimelineMemoizer.defaultCapacity) {
        self.capacity = max(1, capacity)
        #if os(iOS)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryWarning()
            }
        }
        #endif
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    public func handleMemoryWarning() {
        clearAll()
    }

    public func resolve(
        messages: [MumboChatMessage],
        cursors: [MumboReadCursor],
        excludingIdentity: String?,
        socialPreferences: [String: ParticipantSocialPreference],
        presenceParticipants: [PresenceParticipant],
        channelParticipants: [MumboParticipant],
        calendar: Calendar = .current
    ) -> Snapshot {
        let inputs = Inputs(
            messages: messages,
            cursors: cursors,
            excludingIdentity: excludingIdentity,
            socialPreferences: socialPreferences,
            presenceParticipants: presenceParticipants,
            channelParticipants: channelParticipants,
            calendar: calendar
        )

        if let matchIndex = entries.firstIndex(where: { $0.inputs == inputs }) {
            hits += 1
            let entry = entries[matchIndex]
            if matchIndex != entries.count - 1 {
                entries.remove(at: matchIndex)
                entries.append(entry)
            }
            return entry.snapshot
        }

        misses += 1
        let timeline = MumboMessageGrouper.group(messages, calendar: calendar)
        let separatorIDs = Self.computeTimeSeparatorIDs(for: timeline, calendar: calendar)
        let historySenderNames = MumboReadReceiptPolicy.historySenderNames(from: messages)
        let watermarksByMessageID = MumboReadReceiptPolicy.watermarkReadersByMessage(
            messages: messages,
            cursors: cursors,
            excludingIdentity: excludingIdentity,
            socialPreferences: socialPreferences,
            presenceParticipants: presenceParticipants,
            channelParticipants: channelParticipants,
            historySenderNames: historySenderNames
        )
        var positionsByGroupID: [String: [IMessageBubblePosition]] = [:]
        for item in timeline {
            if case let .group(group) = item {
                positionsByGroupID[group.id] = IMessageBubblePosition.classifyGroup(group.messages)
            }
        }
        let snapshot = Snapshot(
            timeline: timeline,
            separatorIDs: separatorIDs,
            historySenderNames: historySenderNames,
            watermarksByMessageID: watermarksByMessageID,
            positionsByGroupID: positionsByGroupID
        )
        entries.append(Entry(inputs: inputs, snapshot: snapshot))
        while entries.count > capacity {
            entries.removeFirst()
            evictions += 1
        }
        return snapshot
    }

    public func clearAll() {
        entries.removeAll(keepingCapacity: false)
    }

    public static func computeTimeSeparatorIDs(
        for timeline: [MumboMessageTimelineItem],
        calendar: Calendar = .current
    ) -> Set<String> {
        var ids = Set<String>()
        var previousDate: Date?
        for item in timeline {
            let itemDate: Date
            switch item {
            case let .systemEvent(event):
                itemDate = event.sentAt
            case let .group(group):
                itemDate = group.startedAt
            }
            if IMessageTimeSeparatorHelper.shouldShowSeparator(
                previousDate: previousDate,
                currentDate: itemDate,
                calendar: calendar
            ) {
                ids.insert(item.id)
            }
            switch item {
            case let .systemEvent(event):
                previousDate = event.sentAt
            case let .group(group):
                previousDate = group.lastSentAt
            }
        }
        return ids
    }
}

private struct ConditionalShadowModifier: ViewModifier {
    let color: Color?
    let radius: CGFloat
    let y: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if let color {
            content.shadow(color: color, radius: radius, y: y)
        } else {
            content
        }
    }
}

// MARK: - Decomposed MessagesView Hosts & Modifiers (iOS Stack Budget #1029)

private struct MessagesLatestReadableMessageKey: Equatable {
    let conversationID: String
    let serverMessageID: String
    let seq: UInt64?
}

private struct MessagesBodyRootHost<Header: View, ScrollArea: View>: View {
    let hasDirectMessageHeader: Bool
    @Binding var isDropTargeted: Bool
    let onDropProviders: ([NSItemProvider]) -> Bool
    @ViewBuilder let header: () -> Header
    @ViewBuilder let scrollArea: () -> ScrollArea

    var body: some View {
        VStack(spacing: 0) {
            if hasDirectMessageHeader {
                header()
            }
            scrollArea()
                .modifier(
                    MessagesDropOverlayModifier(
                        isDropTargeted: $isDropTargeted,
                        onDropProviders: onDropProviders
                    )
                )
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }
}

private struct MessagesDropOverlayModifier: ViewModifier {
    @Binding var isDropTargeted: Bool
    let onDropProviders: ([NSItemProvider]) -> Bool

    func body(content: Content) -> some View {
        content
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay {
                            Label("Drop image to attach", systemImage: "photo.badge.plus")
                                .font(.headline)
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .modifier(ChatGlassCapsuleModifier(isElevated: true))
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                onDropProviders(providers)
            }
    }
}

private struct MessagesScrollStateConfig {
    let timelineAttachmentIDs: [String]
    let isWindowActive: Bool
    let scenePhase: ScenePhase
    let channelID: String
    let directPeerIdentity: String?
    let isJoined: Bool
    let latestReadableServerMessageKey: MessagesLatestReadableMessageKey?
    let timelineIDs: [String]
    let onAppear: () -> Void
    let onAttachmentIDsChanged: () -> Void
    let onActivityChanged: (Bool) -> Void
    let onConversationChanged: () -> Void
    let onJoinChanged: (Bool, Bool) -> Void
    let onLatestReadableChanged: () -> Void
    let onRecomputePinnedHeader: () -> Void
}

#if os(macOS)
private struct MessagesMacStickyHeaderConfig {
    let onStickyTopInsetChanged: (CGFloat) -> Void
    let onStickyHeaderHeightsChanged: ([String: Double]) -> Void
    let onStickyGroupFramesChanged: ([String: StickyGroupFrame]) -> Void
}
#endif

private struct MessagesScrollProxyConfig {
    let bottomAnchorID: String
    let pendingScrollToMessageID: Binding<UUID?>
    let filteredMessagesCount: Int
    let visibleWindowLimit: Int
    let hasActiveTypingIndicator: Bool
    let isLatestMessageVisible: Bool
    let isLockedToBottom: Bool
    let reduceMotion: Bool
    let onResolveNeededWindowLimit: (UUID) -> Int?
    let onSetVisibleWindowLimit: (Int) -> Void
    let onHighlightMessage: (UUID) -> Void
    let onHandleMessageCountChange: (Int, Int, ScrollViewProxy) -> Void
    let onJumpToBottom: (ScrollViewProxy) -> Void
    let onScrollDistanceFromBottomChanged: (CGFloat) -> Void
    let onBottomAnchorChanged: (CGFloat) -> Void
    let onComposerTopChanged: (CGFloat) -> Void
    #if os(macOS)
    let macStickyHeaders: MessagesMacStickyHeaderConfig?
    #else
    let macStickyHeaders: Bool?
    #endif
}

private struct MessagesScrollContentHost<
    TimelineContent: View,
    PinnedHeader: View,
    ScrollToBottomButton: View,
    ComposerContent: View
>: View {
    let scrollIdentity: String
    let bottomAnchorID: String
    let isTimelineEmpty: Bool
    let hasVisibleMessages: Bool
    @ObservedObject var interactionStore: ChatTimelineInteractionStore
    @Binding var swipeRevealOffset: CGFloat
    @Binding var scrollViewportWidth: CGFloat
    let reduceMotion: Bool
    let stateConfig: MessagesScrollStateConfig
    let proxyConfig: MessagesScrollProxyConfig
    let onDismissComposerFocus: () -> Void
    let onRecomputeScrollVisibility: () -> Void
    @ViewBuilder let timelineContent: () -> TimelineContent
    @ViewBuilder let pinnedHeaderContent: () -> PinnedHeader
    @ViewBuilder let scrollToBottomButton: (@escaping () -> Void) -> ScrollToBottomButton
    @ViewBuilder let composerContent: () -> ComposerContent

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ZStack(alignment: .topLeading) {
                    ScrollView {
                        VStack(spacing: 0) {
                            #if os(iOS)
                            // iOS / iPadOS: LazyVStack cell recycling with pinned sender Section headers
                            // (time separators live outside Section header: so they scroll away naturally).
                            LazyVStack(
                                alignment: .leading,
                                spacing: MumboChatStyle.timelineGroupSpacing,
                                pinnedViews: [.sectionHeaders]
                            ) {
                                timelineContent()
                            }
                            .animation(
                                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                                value: proxyConfig.hasActiveTypingIndicator
                            )
                            .padding(.horizontal, MumboChatStyle.timelineHorizontalPadding)
                            .padding(.top, MumboChatStyle.timelineVerticalPadding)
                            .padding(.bottom, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            #else
                            // macOS: Strictly preserve bounded non-lazy VStack fixed-length scrollbar guarantee (#610).
                            VStack(alignment: .leading, spacing: MumboChatStyle.timelineGroupSpacing) {
                                timelineContent()
                            }
                            .animation(
                                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                                value: proxyConfig.hasActiveTypingIndicator
                            )
                            .padding(.horizontal, MumboChatStyle.timelineHorizontalPadding)
                            .padding(.top, MumboChatStyle.timelineVerticalPadding)
                            .padding(.bottom, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            #endif

                            Color.clear
                                .frame(height: 1)
                                .id(bottomAnchorID)
                                .padding(.bottom, MumboChatStyle.timelineVerticalPadding - 4)
                                .modifier(ChatLegacyBottomAnchorProbeModifier())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    onDismissComposerFocus()
                                }
                        }
                    }
                    #if os(iOS)
                    .scrollDismissesKeyboard(.interactively)
                    #endif
                    .modifier(
                        ChatScrollBottomObserverModifier(
                            onDistanceFromBottomChanged: proxyConfig.onScrollDistanceFromBottomChanged
                        )
                    )
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !isTimelineEmpty)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .defaultScrollAnchor(.bottom)
                    .id(scrollIdentity)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 14, coordinateSpace: .named("mumbo-chat-scroll"))
                            .onChanged { value in
                                if interactionStore.activeDragSwipeAllowed == nil {
                                    interactionStore.activeDragSwipeAllowed = interactionStore.canStartTimelineSwipe()
                                }
                                guard interactionStore.activeDragSwipeAllowed == true else { return }
                                let dx = value.translation.width
                                let dy = value.translation.height
                                guard abs(dx) > abs(dy) * 1.4, dx < 0 else { return }
                                let clamped = max(-IMessageBubbleMetrics.swipeTimestampRevealMax, dx * 0.72)
                                swipeRevealOffset = clamped
                            }
                            .onEnded { _ in
                                let wasAllowed = (interactionStore.activeDragSwipeAllowed == true)
                                interactionStore.activeDragSwipeAllowed = nil
                                if wasAllowed || swipeRevealOffset != 0 {
                                    withAnimation(IMessageMotionTokens.swipeSnapBackAnimation(reduceMotion: reduceMotion)) {
                                        swipeRevealOffset = 0
                                    }
                                }
                            }
                    )
                    #if os(macOS)
                    .background {
                        TrackpadHorizontalSwipeOverlay(
                            swipeOffset: $swipeRevealOffset,
                            reduceMotion: reduceMotion,
                            canStartSwipe: {
                                interactionStore.canStartTimelineSwipe()
                            },
                            onTrackingChanged: { active in
                                interactionStore.isTrackpadSwipeActive = active
                            }
                        )
                    }
                    #endif
                    .background {
                        MessagesScrollViewportBackground(
                            interactionStore: interactionStore,
                            scrollViewportWidth: $scrollViewportWidth,
                            onDismissComposerFocus: onDismissComposerFocus,
                            onRecomputeScrollVisibility: onRecomputeScrollVisibility
                        )
                    }
                    #if os(macOS)
                    // Zero-height anchor recording the exact safe-area-aligned top edge in "mumbo-chat-scroll".
                    Color.clear
                        .frame(height: 0)
                        .background(alignment: .top) {
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: StickyHeaderTopInsetKey.self,
                                    value: geo.frame(in: .named("mumbo-chat-scroll")).minY
                                )
                            }
                            .allowsHitTesting(false)
                        }
                        .allowsHitTesting(false)

                    pinnedHeaderContent()
                    #endif
                }
                .modifier(MessagesScrollStateModifier(config: stateConfig))
                .modifier(
                    MessagesScrollProxyModifier(
                        proxy: proxy,
                        hasVisibleMessages: hasVisibleMessages,
                        config: proxyConfig,
                        scrollToBottomButton: scrollToBottomButton,
                        composerContent: composerContent
                    )
                )
            }
        }
    }
}

private struct ChatScrollBottomObserverModifier: ViewModifier {
    let onDistanceFromBottomChanged: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geo in
                MumboScrollBottomPolicy.distanceFromBottom(
                    contentHeight: geo.contentSize.height,
                    visibleMaxY: geo.visibleRect.maxY,
                    containerHeight: geo.containerSize.height,
                    topInset: geo.contentInsets.top,
                    bottomInset: geo.contentInsets.bottom
                )
            } action: { _, distance in
                onDistanceFromBottomChanged(distance)
            }
        } else {
            content
        }
    }
}

private struct ChatLegacyBottomAnchorProbeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content
        } else {
            content.background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: BottomAnchorOffsetKey.self,
                        value: geo.frame(in: .named("mumbo-chat-scroll")).maxY
                    )
                }
            )
        }
    }
}

private struct MessagesScrollViewportBackground: View {
    @ObservedObject var interactionStore: ChatTimelineInteractionStore
    @Binding var scrollViewportWidth: CGFloat
    let onDismissComposerFocus: () -> Void
    let onRecomputeScrollVisibility: () -> Void

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    onDismissComposerFocus()
                }
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        interactionStore.scrollViewportHeight = geo.size.height
                        interactionStore.scrollBottomSafeAreaInset = geo.safeAreaInsets.bottom
                        if abs(geo.size.width - scrollViewportWidth) > 1 {
                            scrollViewportWidth = geo.size.width
                        }
                    }
                    .onChange(of: geo.size.height) { _, newHeight in
                        interactionStore.scrollViewportHeight = newHeight
                        onRecomputeScrollVisibility()
                    }
                    .onChange(of: geo.size.width) { _, newWidth in
                        if abs(newWidth - scrollViewportWidth) > 1 {
                            scrollViewportWidth = newWidth
                        }
                    }
                    .onChange(of: geo.safeAreaInsets.bottom) { _, newInset in
                        interactionStore.scrollBottomSafeAreaInset = newInset
                        onRecomputeScrollVisibility()
                    }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct MessagesScrollStateModifier: ViewModifier {
    let config: MessagesScrollStateConfig

    func body(content: Content) -> some View {
        content
            .onAppear {
                config.onAppear()
            }
            .onChange(of: config.timelineAttachmentIDs) { _, _ in
                config.onAttachmentIDsChanged()
            }
            .onChange(of: config.isWindowActive) { _, nowActive in
                config.onActivityChanged(nowActive)
            }
            .onChange(of: config.scenePhase) { _, newPhase in
                config.onActivityChanged(newPhase == .active)
            }
            .onChange(of: config.channelID) { _, _ in
                config.onConversationChanged()
            }
            .onChange(of: config.directPeerIdentity) { _, _ in
                config.onConversationChanged()
            }
            .onChange(of: config.isJoined) { wasJoined, nowJoined in
                config.onJoinChanged(wasJoined, nowJoined)
            }
            .onChange(of: config.latestReadableServerMessageKey) { _, _ in
                config.onLatestReadableChanged()
            }
            #if os(macOS)
            .onChange(of: config.timelineIDs) { _, _ in
                config.onRecomputePinnedHeader()
            }
            #endif
    }
}

private struct MessagesScrollProxyModifier<ScrollToBottomButton: View, ComposerContent: View>: ViewModifier {
    let proxy: ScrollViewProxy
    let hasVisibleMessages: Bool
    let config: MessagesScrollProxyConfig
    @ViewBuilder let scrollToBottomButton: (@escaping () -> Void) -> ScrollToBottomButton
    @ViewBuilder let composerContent: () -> ComposerContent

    func body(content: Content) -> some View {
        content
            .onChange(of: config.pendingScrollToMessageID.wrappedValue) { _, targetID in
                guard let targetID else { return }
                config.pendingScrollToMessageID.wrappedValue = nil
                if let needed = config.onResolveNeededWindowLimit(targetID) {
                    config.onSetVisibleWindowLimit(needed)
                }
                if config.reduceMotion {
                    proxy.scrollTo(targetID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(targetID, anchor: .center)
                    }
                }
                config.onHighlightMessage(targetID)
            }
            .onPreferenceChange(BottomAnchorOffsetKey.self) { bottomMaxY in
                config.onBottomAnchorChanged(bottomMaxY)
            }
            .onPreferenceChange(ComposerTopOffsetKey.self) { topY in
                config.onComposerTopChanged(topY)
            }
            #if os(macOS)
            .onPreferenceChange(StickyHeaderTopInsetKey.self) { topInset in
                config.macStickyHeaders?.onStickyTopInsetChanged(topInset)
            }
            .onPreferenceChange(StickyGroupHeaderHeightKey.self) { heights in
                config.macStickyHeaders?.onStickyHeaderHeightsChanged(heights)
            }
            .onPreferenceChange(StickyGroupFrameKey.self) { frames in
                config.macStickyHeaders?.onStickyGroupFramesChanged(frames)
            }
            #endif
            .onChange(of: config.filteredMessagesCount) { oldCount, newCount in
                config.onHandleMessageCountChange(oldCount, newCount, proxy)
            }
            #if os(iOS)
            .onChange(of: config.visibleWindowLimit) { oldLimit, newLimit in
                // Folding removes rows above a lazy viewport; stay pinned to the newest message.
                guard newLimit < oldLimit, config.isLockedToBottom else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(config.bottomAnchorID, anchor: .bottom)
                }
            }
            #endif
            .onChange(of: config.hasActiveTypingIndicator) { _, isActive in
                if isActive && config.isLockedToBottom {
                    withAnimation(IMessageMotionTokens.scrollToBottomAnimation(reduceMotion: config.reduceMotion)) {
                        proxy.scrollTo(config.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                MessagesScrollToBottomOverlay(
                    showsScrollToBottomButton: hasVisibleMessages && !config.isLatestMessageVisible,
                    reduceMotion: config.reduceMotion
                ) {
                    scrollToBottomButton {
                        config.onJumpToBottom(proxy)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerContent()
            }
            .coordinateSpace(name: "mumbo-chat-scroll")
    }
}

/// Value-scoped animated overlay hosting the jump-to-bottom button so it animates smoothly
/// on both appear and disappear without re-triggering on unrelated scroll offset changes.
private struct MessagesScrollToBottomOverlay<ButtonContent: View>: View {
    let showsScrollToBottomButton: Bool
    let reduceMotion: Bool
    @ViewBuilder let buttonContent: () -> ButtonContent

    var body: some View {
        ZStack {
            if showsScrollToBottomButton {
                buttonContent()
                    .padding(.bottom, 12)
                    .transition(
                        MumboMotionTokens.floatingControlTransition(reduceMotion: reduceMotion)
                    )
            }
        }
        .animation(
            MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion),
            value: showsScrollToBottomButton
        )
    }
}

/// Concrete jump-to-bottom button with spring press feedback and animated red `unseenCount` badge.
private struct MessagesScrollToBottomButtonView: View {
    let unseenCount: Int
    let reduceMotion: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(
                    width: IMessageBubbleMetrics.scrollToBottomButtonSize,
                    height: IMessageBubbleMetrics.scrollToBottomButtonSize
                )
                .modifier(ChatCircularGlassButtonModifier())
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        if unseenCount > 0 {
                            Text(unseenCount > 99 ? "99+" : "\(unseenCount)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .contentTransition(.numericText())
                                .padding(.horizontal, unseenCount < 10 ? 0 : 5)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(Color.red, in: Capsule())
                                .offset(x: 5, y: -5)
                                .transition(
                                    MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion)
                                )
                        }
                    }
                    .animation(
                        MumboMotionTokens.badgePop(reduceMotion: reduceMotion),
                        value: unseenCount
                    )
                }
        }
        .buttonStyle(MumboInteractivePressButtonStyle())
        .accessibilityLabel(unseenCount > 0 ? "Jump to \(unseenCount) new messages" : "Jump to latest messages")
    }
}

#if os(macOS)
/// Concrete macOS pinned sticky sender overlay that crossfades group handoffs while keeping
/// live scroll push-up offsets un-animated for zero scroll lag or jitter.
private struct MessagesMacPinnedHeaderOverlay<HeaderContent: View>: View {
    let activeGroupID: String?
    let offsetY: CGFloat
    let reduceMotion: Bool
    @ViewBuilder let headerContent: (String) -> HeaderContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let activeGroupID {
                headerContent(activeGroupID)
                    .offset(y: offsetY)
                    .animation(nil, value: offsetY)
                    .id(activeGroupID)
                    .transition(.opacity)
            }
        }
        .animation(
            MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
            value: activeGroupID
        )
        .padding(.bottom, 16)
        .clipped()
    }
}
#endif

#if os(iOS)
private struct MessagesIOSPhotoPickerConfig {
    let isPresented: Binding<Bool>
    let selection: Binding<[PhotosPickerItem]>
    let maxSelectionCount: Int
    let onIngestItems: ([PhotosPickerItem]) -> Void
}
#endif

private struct MessagesAttachmentPickersModifier: ViewModifier {
    @Binding var showingImageImporter: Bool
    @Binding var showingFileImporter: Bool
    let imageAllowedContentTypes: [UTType]
    let onEnqueueImageURLs: ([URL]) -> Void
    let onHandleSelectedFileURLs: ([URL]) -> Void
    #if os(iOS)
    let iOSPhotoPicker: MessagesIOSPhotoPickerConfig?
    #else
    let iOSPhotoPicker: Bool?
    #endif

    func body(content: Content) -> some View {
        let base = content
            .fileImporter(
                isPresented: $showingImageImporter,
                allowedContentTypes: imageAllowedContentTypes,
                allowsMultipleSelection: true
            ) { result in
                if case let .success(urls) = result {
                    onEnqueueImageURLs(urls)
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                if case let .success(urls) = result {
                    onHandleSelectedFileURLs(urls)
                }
            }
        #if os(iOS)
        if let picker = iOSPhotoPicker {
            base
                .onChange(of: picker.selection.wrappedValue) { _, newItems in
                    guard !newItems.isEmpty else { return }
                    picker.selection.wrappedValue = []
                    picker.onIngestItems(newItems)
                }
                .photosPicker(
                    isPresented: picker.isPresented,
                    selection: picker.selection,
                    maxSelectionCount: picker.maxSelectionCount,
                    matching: .any(of: [.images, .livePhotos]),
                    preferredItemEncoding: .current,
                    photoLibrary: .shared()
                )
        } else {
            base
        }
        #else
        base
        #endif
    }
}

#if os(iOS)
private struct MessagesIOSOverlayConfig {
    let quickLookSession: Binding<NativeQuickLookSession?>
    let showingIOSCamera: Binding<Bool>
    let compactSheetMessage: Binding<MumboChatMessage?>
    let isChannelE2EE: Bool
    let isDirectMessage: Bool
    let avatarServerKey: String
    let effectiveAvatarLocalIdentity: String
    let sessionScopeGeneration: UInt64
    let avatarVersionsByID: [String: String]
    let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    let onDismissQuickLook: (UUID) -> Void
    let onUseCameraPhoto: (LivePhotoCapturePayload) -> Void
    let onCancelCamera: () -> Void
    let makeInspectorModel: (MumboChatMessage) -> MumboReaderInspectorModel
    let onCloseInspector: () -> Void
}
#endif

private struct MessagesOverlaySheetsModifier: ViewModifier {
    @Binding var fullscreenLivePhotoAttachment: MumboAttachment?
    @Binding var pendingDeleteMessage: MumboChatMessage?
    @ObservedObject var quickLookFrameStore: MumboQuickLookFrameStore
    let isVoiceCallActive: Bool
    let isAudioOutputMuted: Bool
    let onLoadLivePhotoVideo: ((String) async throws -> Data)?
    let onDeleteMessage: ((MumboChatMessage) async -> Bool)?
    let onDeleteFailure: () -> Void
    #if os(iOS)
    let iOSOverlays: MessagesIOSOverlayConfig?
    #else
    let iOSOverlays: Bool?
    #endif

    @ViewBuilder
    private func livePhotoOverlay(for attachment: MumboAttachment) -> some View {
        MumboLivePhotoFullscreenOverlay(
            attachment: attachment,
            stillImage: quickLookFrameStore.image(for: attachment.id),
            isVoiceCallActive: isVoiceCallActive,
            isAudioOutputMuted: isAudioOutputMuted,
            loadLiveVideo: onLoadLivePhotoVideo.map { loader in
                { try await loader(attachment.id) }
            },
            onDismiss: { fullscreenLivePhotoAttachment = nil }
        )
    }

    func body(content: Content) -> some View {
        let withDeleteDialog = content
            .confirmationDialog(
                String(localized: "Delete Message?"),
                isPresented: Binding(
                    get: { pendingDeleteMessage != nil },
                    set: { presented in
                        if !presented { pendingDeleteMessage = nil }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button(String(localized: "Delete"), role: .destructive) {
                    guard let target = pendingDeleteMessage else { return }
                    pendingDeleteMessage = nil
                    guard let onDeleteMessage else { return }
                    Task {
                        let ok = await onDeleteMessage(target)
                        if !ok {
                            onDeleteFailure()
                        }
                    }
                }
                Button(String(localized: "Cancel"), role: .cancel) {
                    pendingDeleteMessage = nil
                }
            } message: {
                Text(String(localized: "This message will be removed for everyone in this conversation."))
            }

        #if os(iOS)
        if let overlays = iOSOverlays {
            withDeleteDialog
                .background {
                    NativeQuickLookPresenter(
                        session: overlays.quickLookSession.wrappedValue,
                        frameStore: quickLookFrameStore,
                        onDismiss: overlays.onDismissQuickLook
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .fullScreenCover(isPresented: overlays.showingIOSCamera) {
                    MobileCameraCaptureView(
                        isVoiceCallActive: isVoiceCallActive,
                        isAudioOutputMuted: isAudioOutputMuted,
                        isChannelE2EE: overlays.isChannelE2EE,
                        isDirectMessage: overlays.isDirectMessage,
                        onUsePhoto: overlays.onUseCameraPhoto,
                        onCancel: overlays.onCancelCamera
                    )
                }
                .fullScreenCover(item: $fullscreenLivePhotoAttachment) { att in
                    livePhotoOverlay(for: att)
                }
                .sheet(item: overlays.compactSheetMessage) { targetMessage in
                    MumboMessageReaderInspectorView(
                        model: overlays.makeInspectorModel(targetMessage),
                        serverKey: overlays.avatarServerKey,
                        localIdentity: overlays.effectiveAvatarLocalIdentity,
                        sessionScopeGeneration: overlays.sessionScopeGeneration,
                        avatarVersionsByID: overlays.avatarVersionsByID,
                        loadAvatar: overlays.onLoadUserAvatar,
                        showsHeaderChrome: true,
                        onClose: overlays.onCloseInspector
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
        } else {
            withDeleteDialog
        }
        #elseif os(macOS)
        withDeleteDialog
            .sheet(item: $fullscreenLivePhotoAttachment) { att in
                livePhotoOverlay(for: att)
            }
        #else
        withDeleteDialog
        #endif
    }
}

#if os(macOS)
private struct MessagesMacLifecycleConfig {
    let controller: MacQuickLookPanelController
    let frameStore: MumboQuickLookFrameStore
    let isComposerFocused: Bool
    let onSpacebarOpen: (String) -> Void
    let onPasteProviders: ([NSItemProvider]) -> Void
    let onAppear: () -> Void
    let onPresentDebugQuickLook: ([AnyHashable: Any]) -> Void
    let onSetDebugComposerMode: (String) -> Void
}
#endif

private struct MessagesLifecycleModifier: ViewModifier {
    let channelID: String
    let sessionScopeGeneration: UInt64
    let onChannelIDChanged: (String) -> Void
    let onSessionScopeChanged: () -> Void
    let onEscapePressed: () -> KeyPress.Result
    let onDisappear: () -> Void
    #if os(macOS)
    let macLifecycle: MessagesMacLifecycleConfig?
    #else
    let macLifecycle: Bool?
    #endif

    func body(content: Content) -> some View {
        let base = content
            .onChange(of: channelID) { _, newChannelID in
                onChannelIDChanged(newChannelID)
            }
            .onChange(of: sessionScopeGeneration) { _, _ in
                onSessionScopeChanged()
            }
            .onKeyPress(.escape) {
                onEscapePressed()
            }
            .onDisappear {
                onDisappear()
            }
        #if os(macOS)
        if let mac = macLifecycle {
            let macBase = base
                .background {
                    MacQuickLookAnchorView(
                        controller: mac.controller,
                        frameStore: mac.frameStore,
                        isComposerFocused: mac.isComposerFocused,
                        onSpacebarOpen: mac.onSpacebarOpen
                    )
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .onPasteCommand(of: [.image, .png, .tiff, .fileURL]) { providers in
                    mac.onPasteProviders(providers)
                }
                .onAppear {
                    mac.onAppear()
                }
            #if DEBUG
            macBase
                .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferencePresentQuickLook)) { notification in
                    if let info = notification.userInfo {
                        mac.onPresentDebugQuickLook(info)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferenceSetMessageComposerMode)) { notification in
                    if let mode = notification.object as? String {
                        mac.onSetDebugComposerMode(mode)
                    }
                }
            #else
            macBase
            #endif
        } else {
            base
        }
        #else
        base
        #endif
    }
}
