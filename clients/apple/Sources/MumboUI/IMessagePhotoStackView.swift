import MumboCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Canonical Photo Stack Geometry Constants

/// Geometry, fan-tilt, shadow, and gesture constants for iMessage-style Photo Stacks
/// and frameless single-image cards. Mirrored verbatim in `docs/ui-reference/imessage-chat/`.
public enum IMessagePhotoStackMetrics {
    /// Maximum rendered card layers inside a fanned stack to cap GPU & memory overhead.
    public static let maxVisibleLayers: Int = 4
    /// Alternating rotation angles (degrees). Top card is `0°`; background layers stay strictly in `±3°...6°`.
    public static let fanAnglesDegrees: [Double] = [0.0, -4.5, 4.8, -3.2]
    /// Horizontal/vertical displacement per visible stack layer (front-to-back).
    public static let layerOffsets: [CGSize] = [
        .zero,
        CGSize(width: -10, height: 3),
        CGSize(width: 11, height: 4),
        CGSize(width: -6, height: 6)
    ]
    /// Strictly decreasing scale factors per visible stack layer (front-to-back).
    public static let layerScales: [CGFloat] = [1.0, 0.96, 0.92, 0.88]
    /// Minimum horizontal drag distance (pt) to flip the top card to the back/front of the deck.
    public static let swipeCommitThreshold: CGFloat = 48
    /// Spacing between tiles in 2-column `.grid` mode.
    public static let gridSpacing: CGFloat = 6
    /// Corner radius for tiles in 2-column `.grid` mode.
    public static let gridCornerRadius: CGFloat = 12
    /// Corner radius for cards in `.stack` mode.
    public static let stackCornerRadius: CGFloat = 18
    /// Razor-thin inner border width on frameless single photos and stack/grid cards.
    public static let singleImageInnerStrokeWidth: CGFloat = 0.75
    /// Continuous corner radius for frameless single-image attachments.
    public static let singleImageCornerRadius: CGFloat = 16
    /// Maximum card dimensions in fanned `.stack` mode (leaves margin for tilt & offset).
    public static let stackCardMaxWidth: CGFloat = 248
    public static let stackCardMaxHeight: CGFloat = 212
    /// Drop shadow geometry for fanned stack cards.
    public static let stackShadowRadius: CGFloat = 10
    public static let stackShadowYOffset: CGFloat = 4
    /// Light / Dark drop shadow opacity tokens.
    public static let stackShadowOpacityLight: Double = 0.14
    public static let stackShadowOpacityDark: Double = 0.35
    /// Inner stroke opacity tokens.
    public static let innerStrokeOpacityLight: Double = 0.08
    public static let innerStrokeOpacityDark: Double = 0.14
    /// Fixed compact tile size used in 2-column `.grid` mode.
    public static let gridTileWidth: CGFloat = 136
    public static let gridTileHeight: CGFloat = 120
    /// Horizontal bleed reserved around the stack so rotated back cards never clip.
    public static let stackHorizontalMargin: CGFloat = 18
    public static let stackVerticalMargin: CGFloat = 10
}

/// Display layout mode for multi-image attachments (2+ images).
public enum IMessagePhotoStackLayoutMode: String, Equatable, Sendable {
    case stack
    case grid

    public mutating func toggle() {
        self = (self == .stack) ? .grid : .stack
    }
}

/// Pure gesture-deconfliction helpers ensuring drags originating inside an
/// `IMessagePhotoStackView` never trigger the outer chat timeline's left-swipe timestamp reveal.
public enum IMessagePhotoStackGestureLock {
    public enum Direction: Equatable, Sendable {
        case undecided
        case horizontal
        case vertical
    }

    /// Classifies initial drag axis once magnitude reaches `lockThreshold`.
    public static func resolveDirection(
        translation: CGSize,
        lockThreshold: CGFloat = 6
    ) -> Direction {
        let absX = abs(translation.width)
        let absY = abs(translation.height)
        guard max(absX, absY) >= lockThreshold else {
            return .undecided
        }
        return absX >= absY * 0.9 ? .horizontal : .vertical
    }

    /// Returns `true` only when the outer timeline left-swipe gesture is safe to process.
    public static func shouldAllowTimelineSwipe(
        isPointerInsideStack: Bool,
        isDraggingStack: Bool,
        dragStartInStackBounds: Bool
    ) -> Bool {
        !isPointerInsideStack && !isDraggingStack && !dragStartInStackBounds
    }
}

/// Pure, offline-testable state helper governing Photo Stack cycling, badge formatting,
/// mode toggling, Reduce Motion flattening, and VoiceOver summaries.
public struct IMessagePhotoStackState: Equatable, Sendable {
    public let count: Int
    public private(set) var activeIndex: Int
    public private(set) var mode: IMessagePhotoStackLayoutMode

    public init(
        count: Int,
        initialIndex: Int = 0,
        initialMode: IMessagePhotoStackLayoutMode = .stack
    ) {
        self.count = max(0, count)
        if self.count > 0 {
            self.activeIndex = ((initialIndex % self.count) + self.count) % self.count
        } else {
            self.activeIndex = 0
        }
        self.mode = self.count >= 2 ? initialMode : .stack
    }

    public var isStackable: Bool {
        count >= 2
    }

    /// Returns a copy safely clamped to `newCount` so views never read out-of-bounds indices
    /// during a render pass before `.onChange` synchronizes `@State`.
    public func clamped(to newCount: Int) -> IMessagePhotoStackState {
        let safeCount = max(0, newCount)
        if safeCount == count {
            return self
        }
        guard safeCount > 0 else {
            return IMessagePhotoStackState(count: 0, initialIndex: 0, initialMode: .stack)
        }
        let clampedIndex = min(max(0, activeIndex), safeCount - 1)
        let clampedMode: IMessagePhotoStackLayoutMode = safeCount >= 2 ? mode : .stack
        return IMessagePhotoStackState(
            count: safeCount,
            initialIndex: clampedIndex,
            initialMode: clampedMode
        )
    }

    /// Modular step forward to the next photo in the stack.
    public mutating func stepForward() {
        guard count > 1 else { return }
        activeIndex = (activeIndex + 1) % count
    }

    /// Modular step backward to the previous photo in the stack.
    public mutating func stepBackward() {
        guard count > 1 else { return }
        activeIndex = (activeIndex - 1 + count) % count
    }

    /// Commits a card flip when horizontal drag magnitude reaches `threshold`.
    /// Negative drag (swipe left) advances forward; positive drag (swipe right) goes backward.
    @discardableResult
    public mutating func applySwipe(
        translationWidth: CGFloat,
        threshold: CGFloat = IMessagePhotoStackMetrics.swipeCommitThreshold
    ) -> Bool {
        guard count > 1 else { return false }
        if translationWidth <= -threshold {
            stepForward()
            return true
        }
        if translationWidth >= threshold {
            stepBackward()
            return true
        }
        return false
    }

    /// Switches between `.stack` and `.grid` modes when the message has 2+ images.
    public mutating func toggleMode() {
        guard isStackable else { return }
        mode.toggle()
    }

    /// Live counter label shown in the Liquid Glass `1 / N` badge.
    public var badgeText: String {
        guard count > 0 else { return "0 / 0" }
        return "\(activeIndex + 1) / \(count)"
    }

    /// Ordered front-to-back indices capped at `IMessagePhotoStackMetrics.maxVisibleLayers`.
    public var visibleLayerIndices: [Int] {
        guard count > 0 else { return [] }
        let limit = min(count, IMessagePhotoStackMetrics.maxVisibleLayers)
        return (0..<limit).map { (activeIndex + $0) % count }
    }

    /// Rotation angle in degrees for a stack depth layer (`0` = front card).
    /// Flattens to `0°` when `reduceMotion` is enabled.
    public static func rotationDegrees(forLayer layer: Int, reduceMotion: Bool) -> Double {
        guard !reduceMotion else { return 0.0 }
        let clamped = max(0, min(layer, IMessagePhotoStackMetrics.fanAnglesDegrees.count - 1))
        return IMessagePhotoStackMetrics.fanAnglesDegrees[clamped]
    }

    /// Offset for a stack depth layer (`0` = front card).
    /// Under `reduceMotion`, uses calm stacked step cues without playful fanning.
    public static func offset(forLayer layer: Int, reduceMotion: Bool) -> CGSize {
        let clamped = max(0, min(layer, IMessagePhotoStackMetrics.layerOffsets.count - 1))
        if reduceMotion {
            return clamped == 0 ? .zero : CGSize(width: CGFloat(clamped) * 4, height: CGFloat(clamped) * 3)
        }
        return IMessagePhotoStackMetrics.layerOffsets[clamped]
    }

    /// Scale factor for a stack depth layer (`0` = front card).
    public static func scale(forLayer layer: Int) -> CGFloat {
        let clamped = max(0, min(layer, IMessagePhotoStackMetrics.layerScales.count - 1))
        return IMessagePhotoStackMetrics.layerScales[clamped]
    }

    /// VoiceOver summary for the Photo Stack container.
    public var accessibilitySummary: String {
        guard count > 0 else { return "No images" }
        if count == 1 { return "Image attachment" }
        return "Photo stack, \(count) images, showing \(activeIndex + 1) of \(count)"
    }
}

/// Pure, unit-testable inventory of menu items rendered by `IMessagePhotoStackView`'s
/// unified context menu across single images, stacked photo decks, and photo grid tiles.
public struct IMessagePhotoContextMenuItems: Equatable, Sendable {
    public enum LayoutToggleAction: Equatable, Sendable {
        case showAsGrid
        case showAsStack
    }

    public let showsCopyImage: Bool
    public let showsOpenInQuickLook: Bool
    public let layoutToggle: LayoutToggleAction?
    public let copyTextAction: MumboMessageCopyAction
    public let quickReactionEmojis: [String]
    public let showsMoreEmoji: Bool
    public let showsReply: Bool
    public let showsEdit: Bool
    public let showsReadBy: Bool
    public let showsDelete: Bool

    public var hasImageActions: Bool {
        showsCopyImage || showsOpenInQuickLook || layoutToggle != nil
    }

    public var hasMessageActions: Bool {
        copyTextAction != .none
            || !quickReactionEmojis.isEmpty
            || showsMoreEmoji
            || showsReply
            || showsEdit
            || showsReadBy
            || showsDelete
    }

    public static func resolve(
        isExpired: Bool,
        canOpenQuickLook: Bool,
        layoutToggle: LayoutToggleAction?,
        bubbleMenu: MumboMessageBubbleMenuDescriptor?
    ) -> IMessagePhotoContextMenuItems {
        let showsCopyImage = !isExpired
        let showsOpenInQuickLook = !isExpired && canOpenQuickLook
        let copyTextAction = bubbleMenu?.resolveCopyAction(selectedText: nil) ?? .none
        let showsActions = bubbleMenu?.showsMessageActions == true
        let quickReactionEmojis = (showsActions && bubbleMenu?.onToggleReaction != nil)
            ? MumboReactionPolicy.quickEmojis
            : []
        let showsMoreEmoji = showsActions && bubbleMenu?.onToggleReaction != nil && bubbleMenu?.onMoreEmoji != nil
        let showsReply = showsActions && bubbleMenu?.onReply != nil
        let showsEdit = showsActions && bubbleMenu?.onEdit != nil
        let showsReadBy = showsActions && bubbleMenu?.onShowReadBy != nil
        let showsDelete = showsActions && bubbleMenu?.onDelete != nil
        return IMessagePhotoContextMenuItems(
            showsCopyImage: showsCopyImage,
            showsOpenInQuickLook: showsOpenInQuickLook,
            layoutToggle: layoutToggle,
            copyTextAction: copyTextAction,
            quickReactionEmojis: quickReactionEmojis,
            showsMoreEmoji: showsMoreEmoji,
            showsReply: showsReply,
            showsEdit: showsEdit,
            showsReadBy: showsReadBy,
            showsDelete: showsDelete
        )
    }
}

// MARK: - iMessage Photo Stack & Frameless Single-Image View

/// Renders a single image framelessly at its true aspect ratio, or 2+ images as an
/// interactive fanned playing-card Photo Stack with swipe/drag/chevron/arrow cycling,
/// live `1 / N` glass badge, one-tap Stack/Grid toggle, and full-group Quick Look handoff.
public struct IMessagePhotoStackView: View {
    public let attachmentIDs: [String]
    public let attachmentsByID: [String: MumboAttachment]
    public let isOutgoing: Bool
    public let bubblePosition: IMessageBubblePosition
    public let showsTail: Bool
    public let openingAttachmentID: String?
    public let frameStore: MumboQuickLookFrameStore?
    public let prefetchCache: AttachmentPrefetchCache?
    public let preloadedImages: [String: PlatformImage]
    public let onHoverChange: ((String, Bool) -> Void)?
    public let onDragActiveChange: ((Bool) -> Void)?
    public let onInteractionLockChange: ((Bool) -> Void)?
    public let onStackStateChange: ((IMessagePhotoStackState) -> Void)?
    public let loadData: ((String, MumboAttachmentVariant) async throws -> Data)?
    public let onLoadLivePhotoVideo: ((String) async throws -> Data)?
    public let isVoiceCallActive: Bool
    public let isAudioOutputMuted: Bool
    public let retentionPolicy: MumboRetentionPolicy?
    public let bubbleMenu: MumboMessageBubbleMenuDescriptor?
    public let onOpenQuickLook: (([String], Int) -> Void)?

    @State private var stackState: IMessagePhotoStackState
    @GestureState private var dragOffsetX: CGFloat = 0
    @GestureState private var isGestureDragging: Bool = false
    @State private var lockedDragDirection: IMessagePhotoStackGestureLock.Direction = .undecided
    @State private var isHovered: Bool = false
    @State private var decodedImages: [String: PlatformImage] = [:]
    @State private var upgradedOriginalIDs: Set<String> = []
    @State private var originalStates: [String: MumboOriginalDownloadState] = [:]
    @State private var failedIDs: Set<String> = []
    @State private var expiredIDs: Set<String> = []
    @State private var detectedHDRIDs: Set<String> = []
    @State private var loadingIDs: Set<String> = []
    @State private var activeLivePlaybackID: String?
    @State private var liveVideoURLs: [String: URL] = [:]
    @State private var livePlaybackStates: [String: MumboLivePhotoPlaybackState] = [:]
    @State private var liveLoadTasks: [String: Task<Void, Never>] = [:]
    @State private var liveLoadTaskTokens: [String: UUID] = [:]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        attachmentIDs: [String],
        attachmentsByID: [String: MumboAttachment] = [:],
        isOutgoing: Bool = false,
        bubblePosition: IMessageBubblePosition = .single,
        showsTail: Bool = false,
        openingAttachmentID: String? = nil,
        frameStore: MumboQuickLookFrameStore? = nil,
        prefetchCache: AttachmentPrefetchCache? = nil,
        initialMode: IMessagePhotoStackLayoutMode = .stack,
        initialActiveIndex: Int = 0,
        preloadedImages: [String: PlatformImage] = [:],
        onHoverChange: ((String, Bool) -> Void)? = nil,
        onDragActiveChange: ((Bool) -> Void)? = nil,
        onInteractionLockChange: ((Bool) -> Void)? = nil,
        onStackStateChange: ((IMessagePhotoStackState) -> Void)? = nil,
        loadData: ((String, MumboAttachmentVariant) async throws -> Data)? = nil,
        onLoadLivePhotoVideo: ((String) async throws -> Data)? = nil,
        isVoiceCallActive: Bool = false,
        isAudioOutputMuted: Bool = false,
        retentionPolicy: MumboRetentionPolicy? = nil,
        bubbleMenu: MumboMessageBubbleMenuDescriptor? = nil,
        onOpenQuickLook: (([String], Int) -> Void)? = nil
    ) {
        self.attachmentIDs = attachmentIDs
        self.attachmentsByID = attachmentsByID
        self.isOutgoing = isOutgoing
        self.bubblePosition = bubblePosition
        self.showsTail = showsTail
        self.openingAttachmentID = openingAttachmentID
        self.frameStore = frameStore
        self.prefetchCache = prefetchCache
        self.preloadedImages = preloadedImages
        self.onHoverChange = onHoverChange
        self.onDragActiveChange = onDragActiveChange
        self.onInteractionLockChange = onInteractionLockChange
        self.onStackStateChange = onStackStateChange
        self.loadData = loadData
        self.onLoadLivePhotoVideo = onLoadLivePhotoVideo
        self.isVoiceCallActive = isVoiceCallActive
        self.isAudioOutputMuted = isAudioOutputMuted
        self.retentionPolicy = retentionPolicy
        self.bubbleMenu = bubbleMenu
        self.onOpenQuickLook = onOpenQuickLook
        self._stackState = State(
            initialValue: IMessagePhotoStackState(
                count: attachmentIDs.count,
                initialIndex: initialActiveIndex,
                initialMode: initialMode
            )
        )
    }

    private var effectiveState: IMessagePhotoStackState {
        stackState.clamped(to: attachmentIDs.count)
    }

    private var innerStrokeColor: Color {
        colorScheme == .light
            ? Color.black.opacity(IMessagePhotoStackMetrics.innerStrokeOpacityLight)
            : Color.white.opacity(IMessagePhotoStackMetrics.innerStrokeOpacityDark)
    }

    private var stackShadowColor: Color {
        colorScheme == .light
            ? Color.black.opacity(IMessagePhotoStackMetrics.stackShadowOpacityLight)
            : Color.black.opacity(IMessagePhotoStackMetrics.stackShadowOpacityDark)
    }

    public var body: some View {
        Group {
            if attachmentIDs.isEmpty {
                EmptyView()
            } else if loadData == nil && preloadedImages.isEmpty {
                Label(
                    attachmentIDs.count == 1 ? "Image attachment" : "\(attachmentIDs.count) image attachments",
                    systemImage: attachmentIDs.count == 1 ? "photo" : "photo.stack"
                )
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if attachmentIDs.count == 1, let singleID = attachmentIDs.first {
                framelessSingleImage(attachmentID: singleID)
            } else {
                multiImageContainer
            }
        }
        .onChange(of: attachmentIDs.count) { _, newCount in
            if newCount != stackState.count {
                stackState = IMessagePhotoStackState(
                    count: newCount,
                    initialIndex: min(stackState.activeIndex, max(0, newCount - 1)),
                    initialMode: stackState.mode
                )
            }
            startEagerOriginalDownloads()
        }
        .onChange(of: stackState) { _, newState in
            onStackStateChange?(newState)
        }
        .onAppear {
            syncOriginalStatesFromCache()
            startEagerOriginalDownloads()
        }
        .task(id: "\(attachmentIDs.joined(separator: ","))|\(Int(MumboRetinaDecodeTarget.normalizedScale(displayScale) * 10))") {
            await observeOriginalDownloadStates()
        }
        .onDisappear {
            lockedDragDirection = .undecided
            onDragActiveChange?(false)
            onInteractionLockChange?(false)
            for attID in attachmentIDs {
                onHoverChange?(attID, false)
            }
        }
    }

    // MARK: - Single Frameless Image

    private func framelessSingleImage(attachmentID: String) -> some View {
        let side: IMessageBubbleSide = isOutgoing ? .trailing : .leading
        let shape = IMessageBubbleShape(
            position: bubblePosition,
            side: side,
            showsTail: showsTail,
            layoutDirection: layoutDirection,
            outerCornerRadius: IMessagePhotoStackMetrics.singleImageCornerRadius
        )
        let image = resolvedImage(for: attachmentID)
        let metadata = attachmentsByID[attachmentID]
        let sourceSize = resolvedSourceSize(for: attachmentID, fallbackImage: image)
        let cardSize: CGSize = {
            if let sourceSize {
                return MumboImageAspectSizer.cardSize(
                    width: sourceSize.width,
                    height: sourceSize.height,
                    maxWidth: MumboImageAspectSizer.defaultMaxWidth,
                    maxHeight: MumboImageAspectSizer.defaultMaxHeight,
                    minTapDimension: MumboImageAspectSizer.minTapDimension
                )
            }
            return MumboImageAspectSizer.fittedSize(
                width: 0,
                height: 0,
                maxWidth: MumboImageAspectSizer.defaultMaxWidth,
                maxHeight: MumboImageAspectSizer.defaultMaxHeight
            )
        }()
        let isOpening = (openingAttachmentID == attachmentID)
        let origState = originalState(for: attachmentID)
        let expired = isExpired(for: attachmentID)
        let isBlocked = isOpenBlockedByDownload(for: attachmentID) || expired
        let hdr = isHDR(for: attachmentID)
        let live = isLivePhoto(for: attachmentID)
        let isPlayingLive = isLivePlaybackActive(for: attachmentID)
        let placesTailOnRight = shape.placesTailOnPhysicalRight
        let tailGradientColors = (showsTail && !expired)
            ? MumboImageCornerColorSampler.shared.colors(
                for: attachmentID,
                image: image,
                isPhysicalRight: placesTailOnRight
            )
            : []

        return Button {
            handleCardPrimaryAction(attachmentID: attachmentID, at: 0)
        } label: {
            ZStack {
                if showsTail && !expired {
                    shape.fill(
                        LinearGradient(
                            colors: tailGradientColors,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                if expired {
                    MumboExpiredMediaPlaceholderView(
                        retentionPolicy: retentionPolicy,
                        isCompact: cardSize.width < 180 || cardSize.height < 140
                    )
                    .frame(width: cardSize.width, height: cardSize.height)
                } else if isPlayingLive, let videoURL = liveVideoURLs[attachmentID] {
                    MumboInlineLiveVideoPlayerView(
                        fileURL: videoURL,
                        isMuted: isLiveMuted(for: attachmentID),
                        videoGravity: .resizeAspectFill
                    )
                    .frame(width: cardSize.width, height: cardSize.height)
                    .transition(.opacity)
                } else if let image {
                    Image(platformImage: image)
                        .resizable()
                        .allowedDynamicRange(hdr ? .high : .standard)
                        .scaledToFit()
                        .frame(width: cardSize.width, height: cardSize.height)
                } else if failedIDs.contains(attachmentID) {
                    placeholderContent(failed: true)
                        .frame(width: cardSize.width, height: cardSize.height)
                        .background(.ultraThinMaterial)
                } else {
                    placeholderContent(failed: false)
                        .frame(width: cardSize.width, height: cardSize.height)
                        .background(.ultraThinMaterial)
                }

                if isOpening && !expired {
                    Color.black.opacity(0.28)
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    innerStrokeColor,
                    lineWidth: IMessagePhotoStackMetrics.singleImageInnerStrokeWidth
                )
            )
            .shadow(
                color: colorScheme == .light ? Color.black.opacity(0.10) : Color.black.opacity(0.28),
                radius: 6,
                y: 2
            )
            .background {
                if !expired, let frameStore {
                    QuickLookThumbnailFrameProbe(
                        attachmentID: attachmentID,
                        frameStore: frameStore,
                        fillsBounds: false
                    )
                    .id("single-probe-\(attachmentID)")
                    .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isOpening || isBlocked)
        .overlay(alignment: .topLeading) {
            if !expired && live {
                MumboLiveBadgePill(isPlaying: isPlayingLive, isCompact: false)
                    .padding(8)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !expired && hdr {
                MumboHDRBadgePill(isCompact: false)
                    .padding(8)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !expired && live && isPlayingLive && liveVideoURLs[attachmentID] != nil {
                MumboLiveAudioToggleButton(
                    isMuted: isLiveMuted(for: attachmentID),
                    isCompact: false
                ) {
                    toggleLiveAudio(for: attachmentID)
                }
                .padding(8)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !expired && shouldShowOriginalBadge(for: attachmentID) && !isOpening {
                MumboOriginalDownloadBadge(
                    state: origState,
                    isCompact: false,
                    onRetry: { retryOriginalDownload(attachmentID) }
                )
                .padding(8)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        #if os(macOS)
        .onHover { hovering in
            onHoverChange?(attachmentID, hovering)
            onInteractionLockChange?(hovering)
            if live && !expired {
                if hovering {
                    beginLivePlayback(for: attachmentID, isHoverTriggered: true)
                } else {
                    endLivePlayback(for: attachmentID)
                }
            }
        }
        #else
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.35)
                .onEnded { _ in
                    guard live && !expired else { return }
                    triggerSelectionHaptic()
                    if isPlayingLive {
                        endLivePlayback(for: attachmentID)
                    } else {
                        beginLivePlayback(for: attachmentID, isHoverTriggered: false)
                    }
                }
        )
        #endif
        .onAppear {
            if let image, !expired {
                frameStore?.updateImage(attachmentID: attachmentID, image: image)
            }
        }
        .onDisappear {
            endLivePlayback(for: attachmentID)
        }
        .task(id: "\(attachmentID)-\(Int(cardSize.width))x\(Int(cardSize.height))-\(Int(MumboRetinaDecodeTarget.normalizedScale(displayScale) * 10))") {
            await loadThumbnailIfNeeded(attachmentID, logicalSize: cardSize)
        }
        .contextMenu {
            photoContextMenuContent(
                attachmentID: attachmentID,
                index: 0,
                layoutToggle: nil
            )
        }
        .accessibilityLabel(singleImageAccessibilityLabel(metadata: metadata, state: origState))
        .accessibilityHint(quickLookAccessibilityHint(for: attachmentID))
    }

    // MARK: - Unified Photo + Message Context Menu

    @ViewBuilder
    private func photoContextMenuContent(
        attachmentID: String,
        index: Int,
        layoutToggle: IMessagePhotoContextMenuItems.LayoutToggleAction?
    ) -> some View {
        let expired = isExpired(for: attachmentID)
        let isOpening = (openingAttachmentID == attachmentID)
        let isBlocked = isOpenBlockedByDownload(for: attachmentID) || expired
        let items = IMessagePhotoContextMenuItems.resolve(
            isExpired: expired,
            canOpenQuickLook: !isOpening && !isBlocked,
            layoutToggle: layoutToggle,
            bubbleMenu: bubbleMenu
        )

        if let descriptor = bubbleMenu {
            if !items.quickReactionEmojis.isEmpty, let onToggleReaction = descriptor.onToggleReaction {
                Menu {
                    ForEach(items.quickReactionEmojis, id: \.self) { emoji in
                        Button(emoji) {
                            onToggleReaction(emoji)
                        }
                    }
                    if items.showsMoreEmoji, let onMoreEmoji = descriptor.onMoreEmoji {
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
            if items.showsReply, let onReply = descriptor.onReply {
                Button {
                    onReply()
                } label: {
                    Label(MumboBubbleContextMenuLabels.localized("Reply"), systemImage: "arrowshape.turn.up.left")
                }
            }
            if items.showsEdit, let onEdit = descriptor.onEdit {
                Button {
                    onEdit()
                } label: {
                    Label(MumboBubbleContextMenuLabels.localized("Edit"), systemImage: "pencil")
                }
            }
            if items.showsReadBy, let onShowReadBy = descriptor.onShowReadBy {
                Button {
                    onShowReadBy()
                } label: {
                    Label(MumboBubbleContextMenuLabels.localized("Read by…"), systemImage: "eye")
                }
            }
            if let payload = items.copyTextAction.payload {
                Button {
                    descriptor.onCopy(payload)
                } label: {
                    Label(MumboBubbleContextMenuLabels.localized("Copy Text"), systemImage: "doc.on.doc")
                }
            }
        }

        if items.hasImageActions {
            if items.hasMessageActions {
                Divider()
            }
            if items.showsCopyImage {
                Button {
                    copyImageToPasteboard(attachmentID: attachmentID)
                } label: {
                    Label("Copy Image", systemImage: "doc.on.doc")
                }
            }
            if items.showsOpenInQuickLook {
                Button {
                    openQuickLook(at: index)
                } label: {
                    Label("Open in Quick Look", systemImage: "eye")
                }
            }
            if let layoutToggle = items.layoutToggle {
                switch layoutToggle {
                case .showAsGrid:
                    Button {
                        toggleLayoutMode()
                    } label: {
                        Label("Show as Grid", systemImage: "square.grid.2x2")
                    }
                case .showAsStack:
                    Button {
                        toggleLayoutMode()
                    } label: {
                        Label("Show as Stack", systemImage: "square.stack.3d.down.right")
                    }
                }
            }
        }

        if items.showsDelete, let onDelete = bubbleMenu?.onDelete {
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(MumboBubbleContextMenuLabels.localized("Delete"), systemImage: "trash")
            }
        }
    }

    // MARK: - Multi-Image Photo Stack & Grid

    private var multiImageContainer: some View {
        let current = effectiveState
        let activeID = attachmentIDs.indices.contains(current.activeIndex)
            ? attachmentIDs[current.activeIndex]
            : nil
        return VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 6) {
            Group {
                if current.mode == .stack {
                    fannedStackDeck
                        .contextMenu {
                            if let activeID {
                                photoContextMenuContent(
                                    attachmentID: activeID,
                                    index: current.activeIndex,
                                    layoutToggle: .showAsGrid
                                )
                            }
                        }
                        .transition(.opacity)
                } else {
                    twoColumnGrid
                        .transition(.opacity)
                }
            }
        }
        .accessibilityElement(children: current.mode == .stack ? .ignore : .contain)
        .accessibilityLabel(current.mode == .stack ? stackAccessibilitySummary(current: current, activeID: activeID) : "Photo grid, \(attachmentIDs.count) images")
        .accessibilityHint(current.mode == .stack ? (activeID.map { quickLookAccessibilityHint(for: $0) } ?? "") : "")
        .accessibilityActions {
            if current.mode == .stack {
                Button("Next photo") { cycleForward() }
                Button("Previous photo") { cycleBackward() }
                Button("Switch to grid view") { toggleLayoutMode() }
                if let activeID {
                    if case .failed = originalState(for: activeID), shouldUseEagerCacheGate {
                        Button("Retry download") { retryOriginalDownload(activeID) }
                    } else if !isOpenBlockedByDownload(for: activeID) {
                        Button("Open in Quick Look") { openQuickLook(at: current.activeIndex) }
                    }
                }
            }
        }
    }

    private var fannedStackDeck: some View {
        let current = effectiveState
        let visibleIndices = current.visibleLayerIndices.filter { attachmentIDs.indices.contains($0) }
        let cardSize = resolvedStackCardSize()
        let activeID: String? = attachmentIDs.indices.contains(current.activeIndex)
            ? attachmentIDs[current.activeIndex]
            : nil

        return ZStack {
            // Render back-to-front so layer 0 (active top card) sits on top.
            ForEach(Array(visibleIndices.enumerated()).reversed(), id: \.element) { layer, itemIndex in
                let attID = attachmentIDs[itemIndex]
                let isTop = (layer == 0)
                let baseRotation = IMessagePhotoStackState.rotationDegrees(forLayer: layer, reduceMotion: reduceMotion)
                let dragRotation = (isTop && !reduceMotion) ? Double(dragOffsetX / 28.0) : 0.0
                let layerOffset = IMessagePhotoStackState.offset(forLayer: layer, reduceMotion: reduceMotion)
                let layerScale = IMessagePhotoStackState.scale(forLayer: layer)

                stackCardView(
                    attachmentID: attID,
                    size: cardSize,
                    isTopCard: isTop,
                    isOpening: openingAttachmentID == attID
                )
                .scaleEffect(layerScale)
                .rotationEffect(.degrees(baseRotation + dragRotation))
                .offset(
                    x: layerOffset.width + (isTop ? dragOffsetX : 0),
                    y: layerOffset.height
                )
                .zIndex(Double(visibleIndices.count - layer))
                .task(id: "\(attID)-\(Int(cardSize.width))x\(Int(cardSize.height))-\(Int(MumboRetinaDecodeTarget.normalizedScale(displayScale) * 10))") {
                    await loadThumbnailIfNeeded(attID, logicalSize: cardSize)
                }
            }
        }
        .frame(
            width: cardSize.width + IMessagePhotoStackMetrics.stackHorizontalMargin * 2,
            height: cardSize.height + IMessagePhotoStackMetrics.stackVerticalMargin * 2
        )
        .overlay(alignment: .topLeading) {
            HStack(spacing: 4) {
                badgeCapsule
                if let activeID, !isExpired(for: activeID), isLivePhoto(for: activeID) {
                    MumboLiveBadgePill(isPlaying: isLivePlaybackActive(for: activeID), isCompact: true)
                }
            }
            .padding(.top, IMessagePhotoStackMetrics.stackVerticalMargin + 8)
            .padding(.leading, IMessagePhotoStackMetrics.stackHorizontalMargin + 8)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                if let activeID, !isExpired(for: activeID), isHDR(for: activeID) {
                    MumboHDRBadgePill(isCompact: true)
                }
                modeToggleButton(overPhoto: true)
            }
            .padding(.top, IMessagePhotoStackMetrics.stackVerticalMargin + 8)
            .padding(.trailing, IMessagePhotoStackMetrics.stackHorizontalMargin + 8)
        }
        #if os(macOS)
        .overlay(alignment: .leading) {
            if isHovered {
                chevronButton(systemName: "chevron.left", label: "Previous photo") {
                    cycleBackward()
                }
                .padding(.leading, IMessagePhotoStackMetrics.stackHorizontalMargin + 6)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .trailing) {
            if isHovered {
                chevronButton(systemName: "chevron.right", label: "Next photo") {
                    cycleForward()
                }
                .padding(.trailing, IMessagePhotoStackMetrics.stackHorizontalMargin + 6)
                .transition(.opacity)
            }
        }
        #endif
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 6)
                .updating($dragOffsetX) { value, state, _ in
                    let resolved = lockedDragDirection == .undecided
                        ? IMessagePhotoStackGestureLock.resolveDirection(translation: value.translation)
                        : lockedDragDirection
                    guard resolved == .horizontal else { return }
                    state = value.translation.width
                }
                .updating($isGestureDragging) { value, state, _ in
                    let resolved = lockedDragDirection == .undecided
                        ? IMessagePhotoStackGestureLock.resolveDirection(translation: value.translation)
                        : lockedDragDirection
                    if resolved != .undecided {
                        state = true
                    }
                }
                .onChanged { value in
                    if lockedDragDirection == .undecided {
                        let resolved = IMessagePhotoStackGestureLock.resolveDirection(translation: value.translation)
                        if resolved != .undecided {
                            lockedDragDirection = resolved
                        }
                    }
                    onInteractionLockChange?(true)
                }
                .onEnded { value in
                    let resolved = lockedDragDirection == .undecided
                        ? IMessagePhotoStackGestureLock.resolveDirection(translation: value.translation)
                        : lockedDragDirection
                    lockedDragDirection = .undecided
                    onInteractionLockChange?(isHovered)
                    guard resolved == .horizontal else { return }
                    let translation = value.translation.width
                    guard abs(translation) >= IMessagePhotoStackMetrics.swipeCommitThreshold else { return }
                    var updated = effectiveState
                    var didCommit = false
                    withAnimation(IMessageMotionTokens.stackCycleAnimation(reduceMotion: reduceMotion)) {
                        didCommit = updated.applySwipe(translationWidth: translation)
                        stackState = updated
                    }
                    if didCommit,
                       let activeID,
                       attachmentIDs.indices.contains(updated.activeIndex) {
                        let newActiveID = attachmentIDs[updated.activeIndex]
                        if isHovered {
                            onHoverChange?(activeID, false)
                            onHoverChange?(newActiveID, true)
                        }
                        triggerSelectionHaptic()
                    }
                }
        )
        .onChange(of: isGestureDragging) { _, dragging in
            onDragActiveChange?(dragging)
            onInteractionLockChange?(dragging || isHovered)
        }
        #if os(macOS)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
            onInteractionLockChange?(hovering || isGestureDragging)
            let currentIndex = effectiveState.activeIndex
            if attachmentIDs.indices.contains(currentIndex) {
                let currentID = attachmentIDs[currentIndex]
                onHoverChange?(currentID, hovering)
            }
        }
        #endif
        .focusable(true)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            cycleBackward()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            cycleForward()
            return .handled
        }
        .onKeyPress(.space) {
            let idx = effectiveState.activeIndex
            if attachmentIDs.indices.contains(idx) {
                let attID = attachmentIDs[idx]
                if shouldUseEagerCacheGate {
                    switch MumboQuickLookOpenGate.evaluate(state: originalState(for: attID)) {
                    case .allowed:
                        break
                    case .blockedNotReady:
                        retryOriginalDownload(attID)
                        return .handled
                    case .blockedDownloading, .retryRequired, .blockedExpired:
                        return .handled
                    }
                }
            }
            openQuickLook(at: idx)
            return .handled
        }
    }

    private func stackCardView(
        attachmentID: String,
        size: CGSize,
        isTopCard: Bool,
        isOpening: Bool
    ) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: IMessagePhotoStackMetrics.stackCornerRadius,
            style: .continuous
        )
        let image = resolvedImage(for: attachmentID)
        let origState = originalState(for: attachmentID)
        let expired = isExpired(for: attachmentID)
        let isBlockedTop = isTopCard && (isOpenBlockedByDownload(for: attachmentID) || expired)
        let hdr = isHDR(for: attachmentID)
        let live = isLivePhoto(for: attachmentID)
        let isPlayingLive = isTopCard && isLivePlaybackActive(for: attachmentID)

        return Button {
            if isTopCard {
                handleCardPrimaryAction(attachmentID: attachmentID, at: stackState.activeIndex)
            } else {
                cycleForward()
            }
        } label: {
            ZStack {
                shape
                    .fill(.regularMaterial)
                    .overlay(shape.fill(Color.systemGray5.opacity(image == nil ? 0.72 : 0.18)))

                if expired {
                    MumboExpiredMediaPlaceholderView(
                        retentionPolicy: retentionPolicy,
                        isCompact: size.width < 180 || size.height < 140
                    )
                    .frame(width: size.width, height: size.height)
                } else if isPlayingLive, let videoURL = liveVideoURLs[attachmentID] {
                    MumboInlineLiveVideoPlayerView(
                        fileURL: videoURL,
                        isMuted: isLiveMuted(for: attachmentID),
                        videoGravity: .resizeAspectFill
                    )
                    .frame(width: size.width, height: size.height)
                    .transition(.opacity)
                } else if let image {
                    Image(platformImage: image)
                        .resizable()
                        .allowedDynamicRange(hdr ? .high : .standard)
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    placeholderContent(failed: failedIDs.contains(attachmentID))
                }

                if isOpening && !expired {
                    shape.fill(Color.black.opacity(0.28))
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    innerStrokeColor,
                    lineWidth: IMessagePhotoStackMetrics.singleImageInnerStrokeWidth
                )
            )
            .shadow(
                color: stackShadowColor,
                radius: IMessagePhotoStackMetrics.stackShadowRadius,
                y: IMessagePhotoStackMetrics.stackShadowYOffset
            )
            .background {
                if isTopCard, !expired, let frameStore {
                    QuickLookThumbnailFrameProbe(
                        attachmentID: attachmentID,
                        frameStore: frameStore,
                        additionalAttachmentIDs: attachmentIDs.filter { $0 != attachmentID },
                        fillsBounds: true
                    )
                    .id("stack-probe-\(attachmentID)")
                    .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isOpening || isBlockedTop)
        .overlay(alignment: .bottomLeading) {
            if isTopCard && !expired && live && isPlayingLive && liveVideoURLs[attachmentID] != nil {
                MumboLiveAudioToggleButton(
                    isMuted: isLiveMuted(for: attachmentID),
                    isCompact: true
                ) {
                    toggleLiveAudio(for: attachmentID)
                }
                .padding(8)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isTopCard && !expired && shouldShowOriginalBadge(for: attachmentID) && !isOpening {
                MumboOriginalDownloadBadge(
                    state: origState,
                    isCompact: false,
                    onRetry: { retryOriginalDownload(attachmentID) }
                )
                .padding(8)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)))
            }
        }
    }

    private var twoColumnGrid: some View {
        let columns = [
            GridItem(.fixed(IMessagePhotoStackMetrics.gridTileWidth), spacing: IMessagePhotoStackMetrics.gridSpacing),
            GridItem(.fixed(IMessagePhotoStackMetrics.gridTileWidth), spacing: IMessagePhotoStackMetrics.gridSpacing)
        ]

        return VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(attachmentIDs.count) photos")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .modifier(PhotoStackGlassCapsuleModifier(overPhoto: false))
                modeToggleButton(overPhoto: false)
            }

            LazyVGrid(columns: columns, spacing: IMessagePhotoStackMetrics.gridSpacing) {
                ForEach(Array(attachmentIDs.enumerated()), id: \.offset) { index, attID in
                    let tileSize = CGSize(
                        width: IMessagePhotoStackMetrics.gridTileWidth,
                        height: IMessagePhotoStackMetrics.gridTileHeight
                    )
                    gridTile(attachmentID: attID, index: index)
                        .task(id: "\(attID)-grid-\(Int(MumboRetinaDecodeTarget.normalizedScale(displayScale) * 10))") {
                            await loadThumbnailIfNeeded(attID, logicalSize: tileSize)
                        }
                }
            }
        }
    }

    private func gridTile(attachmentID: String, index: Int) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: IMessagePhotoStackMetrics.gridCornerRadius,
            style: .continuous
        )
        let image = resolvedImage(for: attachmentID)
        let isOpening = (openingAttachmentID == attachmentID)
        let origState = originalState(for: attachmentID)
        let expired = isExpired(for: attachmentID)
        let isBlocked = isOpenBlockedByDownload(for: attachmentID) || expired
        let hdr = isHDR(for: attachmentID)
        let live = isLivePhoto(for: attachmentID)
        let isPlayingLive = isLivePlaybackActive(for: attachmentID)

        return Button {
            handleCardPrimaryAction(attachmentID: attachmentID, at: index)
        } label: {
            ZStack {
                shape
                    .fill(.regularMaterial)
                    .overlay(shape.fill(Color.systemGray5.opacity(image == nil ? 0.72 : 0.18)))

                if expired {
                    MumboExpiredMediaPlaceholderView(
                        retentionPolicy: retentionPolicy,
                        isCompact: true
                    )
                    .frame(
                        width: IMessagePhotoStackMetrics.gridTileWidth,
                        height: IMessagePhotoStackMetrics.gridTileHeight
                    )
                } else if isPlayingLive, let videoURL = liveVideoURLs[attachmentID] {
                    MumboInlineLiveVideoPlayerView(
                        fileURL: videoURL,
                        isMuted: isLiveMuted(for: attachmentID),
                        videoGravity: .resizeAspectFill
                    )
                    .frame(
                        width: IMessagePhotoStackMetrics.gridTileWidth,
                        height: IMessagePhotoStackMetrics.gridTileHeight
                    )
                } else if let image {
                    Image(platformImage: image)
                        .resizable()
                        .allowedDynamicRange(hdr ? .high : .standard)
                        .scaledToFill()
                        .frame(
                            width: IMessagePhotoStackMetrics.gridTileWidth,
                            height: IMessagePhotoStackMetrics.gridTileHeight
                        )
                        .clipped()
                } else {
                    placeholderContent(failed: failedIDs.contains(attachmentID))
                }

                if isOpening && !expired {
                    shape.fill(Color.black.opacity(0.28))
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                }
            }
            .frame(
                width: IMessagePhotoStackMetrics.gridTileWidth,
                height: IMessagePhotoStackMetrics.gridTileHeight
            )
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    innerStrokeColor,
                    lineWidth: IMessagePhotoStackMetrics.singleImageInnerStrokeWidth
                )
            )
            .shadow(
                color: colorScheme == .light ? Color.black.opacity(0.08) : Color.black.opacity(0.24),
                radius: 4,
                y: 2
            )
            .background {
                if !expired, let frameStore {
                    QuickLookThumbnailFrameProbe(
                        attachmentID: attachmentID,
                        frameStore: frameStore,
                        fillsBounds: true
                    )
                    .id("grid-probe-\(attachmentID)")
                    .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isOpening || isBlocked)
        .overlay(alignment: .topLeading) {
            if !expired && live {
                MumboLiveBadgePill(isPlaying: isPlayingLive, isCompact: true)
                    .padding(6)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !expired && hdr {
                MumboHDRBadgePill(isCompact: true)
                    .padding(6)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !expired && live && isPlayingLive && liveVideoURLs[attachmentID] != nil {
                MumboLiveAudioToggleButton(
                    isMuted: isLiveMuted(for: attachmentID),
                    isCompact: true
                ) {
                    toggleLiveAudio(for: attachmentID)
                }
                .padding(6)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !expired && shouldShowOriginalBadge(for: attachmentID) && !isOpening {
                MumboOriginalDownloadBadge(
                    state: origState,
                    isCompact: true,
                    onRetry: { retryOriginalDownload(attachmentID) }
                )
                .padding(6)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        #if os(macOS)
        .onHover { hovering in
            onHoverChange?(attachmentID, hovering)
            onInteractionLockChange?(hovering)
            if live && !expired {
                if hovering {
                    beginLivePlayback(for: attachmentID, isHoverTriggered: true)
                } else {
                    endLivePlayback(for: attachmentID)
                }
            }
        }
        #endif
        .onDisappear {
            endLivePlayback(for: attachmentID)
        }
        .accessibilityLabel(gridTileAccessibilityLabel(index: index, state: origState))
        .accessibilityHint(quickLookAccessibilityHint(for: attachmentID))
        .contextMenu {
            photoContextMenuContent(
                attachmentID: attachmentID,
                index: index,
                layoutToggle: .showAsStack
            )
        }
    }

    // MARK: - Overlay Controls

    private var badgeCapsule: some View {
        Text(effectiveState.badgeText)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .modifier(PhotoStackGlassCapsuleModifier(overPhoto: true))
            .accessibilityHidden(true)
    }

    private func modeToggleButton(overPhoto: Bool) -> some View {
        let currentMode = effectiveState.mode
        return Button {
            toggleLayoutMode()
        } label: {
            Image(systemName: currentMode == .stack ? "square.grid.2x2" : "square.stack.3d.down.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(overPhoto ? Color.white : Color.primary)
                .frame(width: 26, height: 24)
                .modifier(PhotoStackGlassCapsuleModifier(overPhoto: overPhoto))
        }
        .buttonStyle(.plain)
        .help(currentMode == .stack ? "Show as grid" : "Show as stack")
        .accessibilityLabel(currentMode == .stack ? "Switch to grid view" : "Switch to stack view")
    }

    private func chevronButton(
        systemName: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .modifier(PhotoStackGlassCircleModifier())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Actions & Helpers

    private func cycleForward() {
        var updated = effectiveState
        guard attachmentIDs.indices.contains(updated.activeIndex) else { return }
        let oldID = attachmentIDs[updated.activeIndex]
        withAnimation(IMessageMotionTokens.stackCycleAnimation(reduceMotion: reduceMotion)) {
            updated.stepForward()
            stackState = updated
        }
        if isHovered, attachmentIDs.indices.contains(updated.activeIndex) {
            let newID = attachmentIDs[updated.activeIndex]
            onHoverChange?(oldID, false)
            onHoverChange?(newID, true)
        }
        triggerSelectionHaptic()
    }

    private func cycleBackward() {
        var updated = effectiveState
        guard attachmentIDs.indices.contains(updated.activeIndex) else { return }
        let oldID = attachmentIDs[updated.activeIndex]
        withAnimation(IMessageMotionTokens.stackCycleAnimation(reduceMotion: reduceMotion)) {
            updated.stepBackward()
            stackState = updated
        }
        if isHovered, attachmentIDs.indices.contains(updated.activeIndex) {
            let newID = attachmentIDs[updated.activeIndex]
            onHoverChange?(oldID, false)
            onHoverChange?(newID, true)
        }
        triggerSelectionHaptic()
    }

    private func toggleLayoutMode() {
        var updated = effectiveState
        withAnimation(IMessageMotionTokens.stackModeToggleAnimation(reduceMotion: reduceMotion)) {
            updated.toggleMode()
            stackState = updated
        }
        triggerSelectionHaptic()
    }

    private func openQuickLook(at index: Int) {
        guard attachmentIDs.indices.contains(index) else { return }
        let targetID = attachmentIDs[index]
        if let image = resolvedImage(for: targetID) {
            frameStore?.updateImage(attachmentID: targetID, image: image)
        }
        onOpenQuickLook?(attachmentIDs, index)
    }

    private func resolvedSourceSize(for attachmentID: String, fallbackImage: PlatformImage? = nil) -> CGSize? {
        if let meta = attachmentsByID[attachmentID], meta.width > 0, meta.height > 0 {
            let size = CGSize(width: meta.width, height: meta.height)
            MumboAttachmentDimensionCache.shared.record(size, for: attachmentID)
            return size
        }
        if let cachedPixel = prefetchCache?.cachedOriginalPixelSize(for: attachmentID),
           cachedPixel.width > 0, cachedPixel.height > 0 {
            MumboAttachmentDimensionCache.shared.record(cachedPixel, for: attachmentID)
            return cachedPixel
        }
        if let remembered = MumboAttachmentDimensionCache.shared.size(for: attachmentID) {
            return remembered
        }
        if let img = fallbackImage ?? decodedImages[attachmentID] ?? preloadedImages[attachmentID],
           let px = MumboImageAspectSizer.pixelSize(of: img) {
            MumboAttachmentDimensionCache.shared.record(px, for: attachmentID)
            return px
        }
        return nil
    }

    private func resolvedImage(for attachmentID: String) -> PlatformImage? {
        if let local = decodedImages[attachmentID] ?? preloadedImages[attachmentID] {
            return local
        }
        guard let prefetchCache else { return nil }
        let logicalSize = logicalSizeForCurrentPresentation(attachmentID: attachmentID)
        let scale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: logicalSize,
            displayScale: scale
        )
        return prefetchCache.cachedImage(attachmentID: attachmentID, variant: .original, maxPixelSize: maxPixel)
            ?? prefetchCache.cachedImage(attachmentID: attachmentID, variant: .thumb, maxPixelSize: maxPixel)
    }

    private func copyImageToPasteboard(attachmentID: String) {
        #if os(macOS)
        if let origURL = prefetchCache?.cachedOriginalFileURL(for: attachmentID),
           let data = try? Data(contentsOf: origURL),
           let image = NSImage(data: data) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([image])
            if let tiff = image.tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
            return
        }
        if let image = resolvedImage(for: attachmentID) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([image])
            return
        }
        if let loadData {
            Task { @MainActor in
                guard let data = try? await loadData(attachmentID, .original),
                      let image = NSImage(data: data) else {
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.writeObjects([image])
                if let tiff = image.tiffRepresentation {
                    pasteboard.setData(tiff, forType: .tiff)
                }
            }
        }
        #elseif os(iOS)
        if let origURL = prefetchCache?.cachedOriginalFileURL(for: attachmentID),
           let image = UIImage(contentsOfFile: origURL.path) {
            UIPasteboard.general.image = image
            return
        }
        if let image = resolvedImage(for: attachmentID) {
            UIPasteboard.general.image = image
            return
        }
        if let loadData {
            Task { @MainActor in
                guard let data = try? await loadData(attachmentID, .original),
                      let image = UIImage(data: data) else {
                    return
                }
                UIPasteboard.general.image = image
            }
        }
        #endif
    }

    private func resolvedStackCardSize() -> CGSize {
        if let firstID = attachmentIDs.first,
           let sourceSize = resolvedSourceSize(for: firstID) {
            let ratio = sourceSize.width / max(1, sourceSize.height)
            if ratio >= 1.15 {
                // Landscape deck
                return CGSize(
                    width: IMessagePhotoStackMetrics.stackCardMaxWidth,
                    height: min(IMessagePhotoStackMetrics.stackCardMaxHeight, max(156, IMessagePhotoStackMetrics.stackCardMaxWidth / min(ratio, 1.65)))
                )
            } else if ratio <= 0.85 {
                // Portrait deck
                return CGSize(
                    width: min(IMessagePhotoStackMetrics.stackCardMaxWidth, max(156, IMessagePhotoStackMetrics.stackCardMaxHeight * max(ratio, 0.72))),
                    height: IMessagePhotoStackMetrics.stackCardMaxHeight
                )
            }
        }
        return CGSize(width: 224, height: 196)
    }

    private var shouldUseEagerCacheGate: Bool {
        prefetchCache != nil && loadData != nil
    }

    private func originalState(for attachmentID: String) -> MumboOriginalDownloadState {
        guard let prefetchCache else { return .idle }
        if let tracked = originalStates[attachmentID] {
            if case .idle = tracked {
                let live = prefetchCache.originalDownloadState(for: attachmentID)
                if live != .idle { return live }
            }
            return tracked
        }
        return prefetchCache.originalDownloadState(for: attachmentID)
    }

    private func isOpenBlockedByDownload(for attachmentID: String) -> Bool {
        guard shouldUseEagerCacheGate else { return false }
        let state = originalState(for: attachmentID)
        return state.isDownloading || state.isExpired
    }

    private func isExpired(for attachmentID: String) -> Bool {
        expiredIDs.contains(attachmentID) || originalState(for: attachmentID).isExpired
    }

    private func isHDR(for attachmentID: String) -> Bool {
        attachmentsByID[attachmentID]?.isHDREnabled == true || detectedHDRIDs.contains(attachmentID)
    }

    private func isLivePhoto(for attachmentID: String) -> Bool {
        attachmentsByID[attachmentID]?.isLivePhoto == true
    }

    private func isLivePlaybackActive(for attachmentID: String) -> Bool {
        activeLivePlaybackID == attachmentID && livePlaybackStates[attachmentID]?.isPlaying == true
    }

    private func isLiveMuted(for attachmentID: String) -> Bool {
        livePlaybackStates[attachmentID]?.isMuted
            ?? MumboLivePhotoPlaybackPolicy.defaultMuted(
                isVoiceCallActive: isVoiceCallActive,
                isAudioOutputMuted: isAudioOutputMuted,
                isHoverTriggered: true
            )
    }

    private func toggleLiveAudio(for attachmentID: String) {
        var state = livePlaybackStates[attachmentID] ?? MumboLivePhotoPlaybackState()
        state.toggleAudio()
        livePlaybackStates[attachmentID] = state
    }

    private func beginLivePlayback(for attachmentID: String, isHoverTriggered: Bool) {
        guard isLivePhoto(for: attachmentID), !isExpired(for: attachmentID) else { return }
        if let previous = activeLivePlaybackID, previous != attachmentID {
            endLivePlayback(for: previous)
        }
        activeLivePlaybackID = attachmentID
        var state = livePlaybackStates[attachmentID] ?? MumboLivePhotoPlaybackState()
        state.beginPlayback(
            isVoiceCallActive: isVoiceCallActive,
            isAudioOutputMuted: isAudioOutputMuted,
            isHoverTriggered: isHoverTriggered
        )
        livePlaybackStates[attachmentID] = state
        if liveVideoURLs[attachmentID] != nil { return }
        guard let onLoadLivePhotoVideo else { return }
        liveLoadTasks[attachmentID]?.cancel()
        let taskToken = UUID()
        liveLoadTaskTokens[attachmentID] = taskToken
        let mimeType = attachmentsByID[attachmentID]?.liveVideoMIMEType
        liveLoadTasks[attachmentID] = Task { @MainActor in
            defer {
                if liveLoadTaskTokens[attachmentID] == taskToken {
                    liveLoadTaskTokens.removeValue(forKey: attachmentID)
                    liveLoadTasks.removeValue(forKey: attachmentID)
                }
            }
            do {
                let data = try await onLoadLivePhotoVideo(attachmentID)
                guard !Task.isCancelled, liveLoadTaskTokens[attachmentID] == taskToken else { return }
                let fileURL = try MumboLiveVideoTempStore.shared.writeVideo(
                    data: data,
                    attachmentID: attachmentID,
                    mimeType: mimeType
                )
                guard !Task.isCancelled,
                      activeLivePlaybackID == attachmentID,
                      liveLoadTaskTokens[attachmentID] == taskToken else {
                    MumboLiveVideoTempStore.shared.removeVideo(for: attachmentID)
                    return
                }
                liveVideoURLs[attachmentID] = fileURL
            } catch let apiError as MumboAPIError where apiError.isAttachmentExpired {
                guard liveLoadTaskTokens[attachmentID] == taskToken else { return }
                expiredIDs.insert(attachmentID)
                prefetchCache?.markExpired(attachmentID: attachmentID)
                endLivePlayback(for: attachmentID)
            } catch {
                guard liveLoadTaskTokens[attachmentID] == taskToken else { return }
                endLivePlayback(for: attachmentID)
            }
        }
    }

    private func endLivePlayback(for attachmentID: String) {
        liveLoadTasks[attachmentID]?.cancel()
        liveLoadTasks.removeValue(forKey: attachmentID)
        liveLoadTaskTokens.removeValue(forKey: attachmentID)
        var state = livePlaybackStates[attachmentID] ?? MumboLivePhotoPlaybackState()
        state.endPlayback()
        livePlaybackStates[attachmentID] = state
        if activeLivePlaybackID == attachmentID {
            activeLivePlaybackID = nil
        }
        if liveVideoURLs.removeValue(forKey: attachmentID) != nil {
            MumboLiveVideoTempStore.shared.removeVideo(for: attachmentID)
        }
    }

    private func shouldShowOriginalBadge(for attachmentID: String) -> Bool {
        guard shouldUseEagerCacheGate else { return false }
        switch originalState(for: attachmentID) {
        case .downloading, .failed:
            return true
        case .idle, .ready, .expired:
            return false
        }
    }

    private func handleCardPrimaryAction(attachmentID: String, at index: Int) {
        if isExpired(for: attachmentID) {
            return
        }
        guard shouldUseEagerCacheGate else {
            openQuickLook(at: index)
            return
        }
        switch MumboQuickLookOpenGate.evaluate(state: originalState(for: attachmentID)) {
        case .allowed:
            openQuickLook(at: index)
        case .blockedNotReady, .retryRequired:
            retryOriginalDownload(attachmentID)
        case .blockedDownloading, .blockedExpired:
            break
        }
    }

    private func syncOriginalStatesFromCache() {
        guard let prefetchCache else { return }
        var updated = originalStates
        for attID in attachmentIDs {
            updated[attID] = prefetchCache.originalDownloadState(for: attID)
        }
        originalStates = updated
    }

    private func startEagerOriginalDownloads() {
        guard let prefetchCache, let loadData, !attachmentIDs.isEmpty else { return }
        prefetchCache.enqueueEagerOriginalDownloads(
            attachmentIDs: attachmentIDs,
            metadataByID: attachmentsByID,
            loadData: loadData
        )
        syncOriginalStatesFromCache()
    }

    private func retryOriginalDownload(_ attachmentID: String) {
        guard let prefetchCache, let loadData else { return }
        withAnimation(reduceMotion ? IMessageMotionTokens.reducedMotionFade : .easeOut(duration: 0.16)) {
            originalStates[attachmentID] = .downloading
        }
        prefetchCache.retryOriginalDownload(
            attachmentID: attachmentID,
            metadata: attachmentsByID[attachmentID],
            loadData: loadData
        )
    }

    private func observeOriginalDownloadStates() async {
        guard let prefetchCache else { return }
        let watchedIDs = Set(attachmentIDs)
        guard !watchedIDs.isEmpty else { return }

        let stream = prefetchCache.stateChanges()
        startEagerOriginalDownloads()

        // Upgrade any already-cached `.original` cards immediately.
        for attID in attachmentIDs {
            let state = prefetchCache.originalDownloadState(for: attID)
            originalStates[attID] = state
            if case let .ready(fileURL) = state {
                await upgradeToReadyOriginal(attID, fileURL: fileURL)
            }
        }

        for await change in stream {
            guard !Task.isCancelled else { return }
            guard watchedIDs.contains(change.attachmentID) else { continue }
            withAnimation(reduceMotion ? IMessageMotionTokens.reducedMotionFade : .easeOut(duration: 0.16)) {
                originalStates[change.attachmentID] = change.state
            }
            if case let .ready(fileURL) = change.state {
                await upgradeToReadyOriginal(change.attachmentID, fileURL: fileURL)
            } else if case .expired = change.state {
                expiredIDs.insert(change.attachmentID)
                failedIDs.remove(change.attachmentID)
                decodedImages.removeValue(forKey: change.attachmentID)
                upgradedOriginalIDs.remove(change.attachmentID)
                endLivePlayback(for: change.attachmentID)
            } else if case .idle = change.state {
                upgradedOriginalIDs.remove(change.attachmentID)
            }
        }
    }

    private func logicalSizeForCurrentPresentation(attachmentID: String) -> CGSize {
        if attachmentIDs.count == 1 {
            let sourceSize = resolvedSourceSize(for: attachmentID)
            if let sourceSize {
                return MumboImageAspectSizer.cardSize(
                    width: sourceSize.width,
                    height: sourceSize.height,
                    maxWidth: MumboImageAspectSizer.defaultMaxWidth,
                    maxHeight: MumboImageAspectSizer.defaultMaxHeight,
                    minTapDimension: MumboImageAspectSizer.minTapDimension
                )
            }
            return MumboImageAspectSizer.fittedSize(
                width: 0,
                height: 0,
                maxWidth: MumboImageAspectSizer.defaultMaxWidth,
                maxHeight: MumboImageAspectSizer.defaultMaxHeight
            )
        }
        if effectiveState.mode == .grid {
            return CGSize(
                width: IMessagePhotoStackMetrics.gridTileWidth,
                height: IMessagePhotoStackMetrics.gridTileHeight
            )
        }
        return resolvedStackCardSize()
    }

    private func upgradeToReadyOriginal(_ attachmentID: String, fileURL: URL) async {
        let logicalSize = logicalSizeForCurrentPresentation(attachmentID: attachmentID)
        let scale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: logicalSize,
            displayScale: scale
        )
        let mimeType = attachmentsByID[attachmentID]?.mimeType

        if let cached = prefetchCache?.cachedImage(
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: maxPixel
        ) {
            if let px = MumboImageAspectSizer.pixelSize(of: cached) {
                MumboAttachmentDimensionCache.shared.record(px, for: attachmentID)
            }
            decodedImages[attachmentID] = cached
            upgradedOriginalIDs.insert(attachmentID)
            failedIDs.remove(attachmentID)
            frameStore?.updateImage(attachmentID: attachmentID, image: cached)
            return
        }

        let decoded = await Task.detached(priority: .utility) {
            let wantsHDR = self.attachmentsByID[attachmentID]?.isHDREnabled == true
                || MumboImageIODecoder.hasHDRGainMap(at: fileURL, mimeType: mimeType)
            let img = MumboImageIODecoder.decodeThumbnail(
                at: fileURL,
                maxPixelSize: maxPixel,
                displayScale: scale,
                mimeType: mimeType,
                decodeHDR: wantsHDR
            )
            return (img, wantsHDR)
        }.value
        guard !Task.isCancelled else { return }
        if decoded.1 {
            detectedHDRIDs.insert(attachmentID)
        }
        guard let image = decoded.0 else { return }
        if let px = MumboImageAspectSizer.pixelSize(of: image) {
            MumboAttachmentDimensionCache.shared.record(px, for: attachmentID)
        }
        decodedImages[attachmentID] = image
        upgradedOriginalIDs.insert(attachmentID)
        failedIDs.remove(attachmentID)
        frameStore?.updateImage(attachmentID: attachmentID, image: image)
        prefetchCache?.storeImage(
            image,
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: maxPixel
        )
    }

    private func loadThumbnailIfNeeded(_ attachmentID: String, logicalSize: CGSize) async {
        let scale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: logicalSize,
            displayScale: scale
        )
        let metadata = attachmentsByID[attachmentID]

        if let cachedOriginal = prefetchCache?.cachedImage(
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: maxPixel
        ) {
            decodedImages[attachmentID] = cachedOriginal
            upgradedOriginalIDs.insert(attachmentID)
            frameStore?.updateImage(attachmentID: attachmentID, image: cachedOriginal)
            if let origURL = prefetchCache?.cachedOriginalFileURL(for: attachmentID) {
                originalStates[attachmentID] = .ready(origURL)
            }
            return
        }

        if let cachedOrigURL = prefetchCache?.cachedOriginalFileURL(for: attachmentID) {
            originalStates[attachmentID] = .ready(cachedOrigURL)
            await upgradeToReadyOriginal(attachmentID, fileURL: cachedOrigURL)
            if decodedImages[attachmentID] != nil {
                return
            }
        }

        if resolvedImage(for: attachmentID) != nil && (prefetchCache == nil || upgradedOriginalIDs.contains(attachmentID)) {
            return
        }

        if loadingIDs.contains(attachmentID) {
            return
        }
        guard let loadData else { return }
        loadingIDs.insert(attachmentID)
        failedIDs.remove(attachmentID)
        defer { loadingIDs.remove(attachmentID) }

        // Ensure eager background `.original` download is started immediately on receipt/appear.
        if let prefetchCache {
            prefetchCache.enqueueEagerOriginalDownloads(
                attachmentIDs: [attachmentID],
                metadataByID: attachmentsByID,
                loadData: loadData
            )
            originalStates[attachmentID] = prefetchCache.originalDownloadState(for: attachmentID)
        }

        if let cachedThumb = prefetchCache?.cachedImage(
            attachmentID: attachmentID,
            variant: .thumb,
            maxPixelSize: maxPixel
        ) {
            if !upgradedOriginalIDs.contains(attachmentID) {
                decodedImages[attachmentID] = cachedThumb
                frameStore?.updateImage(attachmentID: attachmentID, image: cachedThumb)
            }
        } else {
            do {
                let data = try await loadData(attachmentID, .thumb)
                guard !Task.isCancelled else { return }
                let wantsHDR = metadata?.isHDREnabled == true
                    || MumboImageIODecoder.hasHDRGainMap(from: data, mimeType: metadata?.mimeType)
                if wantsHDR {
                    detectedHDRIDs.insert(attachmentID)
                }
                let decoded = MumboImageIODecoder.decodeThumbnail(
                    from: data,
                    maxPixelSize: maxPixel,
                    displayScale: scale,
                    mimeType: metadata?.mimeType,
                    decodeHDR: wantsHDR
                ) ?? MumboImageCompressor.decodePlatformImage(from: data)
                if let decoded {
                    if let px = MumboImageAspectSizer.pixelSize(of: decoded) {
                        MumboAttachmentDimensionCache.shared.record(px, for: attachmentID)
                    }
                    // Never downgrade an already-decoded `.original` preview with `.thumb`.
                    if !upgradedOriginalIDs.contains(attachmentID) {
                        decodedImages[attachmentID] = decoded
                        frameStore?.updateImage(attachmentID: attachmentID, image: decoded)
                    }
                    prefetchCache?.storeImage(
                        decoded,
                        attachmentID: attachmentID,
                        variant: .thumb,
                        maxPixelSize: maxPixel
                    )
                } else {
                    failedIDs.insert(attachmentID)
                    return
                }
            } catch let apiError as MumboAPIError where apiError.isAttachmentExpired {
                expiredIDs.insert(attachmentID)
                failedIDs.remove(attachmentID)
                decodedImages.removeValue(forKey: attachmentID)
                upgradedOriginalIDs.remove(attachmentID)
                originalStates[attachmentID] = .expired
                prefetchCache?.markExpired(attachmentID: attachmentID)
                return
            } catch {
                if resolvedImage(for: attachmentID) == nil {
                    failedIDs.insert(attachmentID)
                }
                return
            }
        }

        // Legacy non-cache fallback when prefetchCache is nil.
        guard let prefetchCache else { return }
        if !upgradedOriginalIDs.contains(attachmentID),
           let origURL = prefetchCache.cachedOriginalFileURL(for: attachmentID) {
            originalStates[attachmentID] = .ready(origURL)
            await upgradeToReadyOriginal(attachmentID, fileURL: origURL)
        }
    }

    private func placeholderContent(failed: Bool) -> some View {
        VStack(spacing: 6) {
            if failed {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("Failed to load")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private func singleImageAccessibilityLabel(
        metadata: MumboAttachment?,
        state: MumboOriginalDownloadState
    ) -> String {
        if state.isExpired {
            return String(localized: "Media expired")
        }
        var parts: [String] = []
        if metadata?.isLivePhoto == true {
            parts.append(String(localized: "Live Photo"))
        } else {
            parts.append("Image attachment")
        }
        if metadata?.isHDREnabled == true {
            parts.append(String(localized: "HDR"))
        }
        if let metadata, metadata.width > 0, metadata.height > 0 {
            parts.append("\(metadata.width) by \(metadata.height)")
        }
        if shouldUseEagerCacheGate {
            switch state {
            case .downloading:
                parts.append(String(localized: "Downloading full-resolution image"))
            case .failed:
                parts.append(String(localized: "Full-resolution download failed"))
            case .expired:
                return String(localized: "Media expired")
            case .idle, .ready:
                break
            }
        }
        return parts.joined(separator: ", ")
    }

    private func stackAccessibilitySummary(
        current: IMessagePhotoStackState,
        activeID: String?
    ) -> String {
        guard let activeID else {
            return current.accessibilitySummary
        }
        if isExpired(for: activeID) {
            return "\(current.accessibilitySummary), \(String(localized: "Media expired"))"
        }
        var parts = [current.accessibilitySummary]
        if isLivePhoto(for: activeID) {
            parts.append(String(localized: "Live Photo"))
        }
        if isHDR(for: activeID) {
            parts.append(String(localized: "HDR"))
        }
        guard shouldUseEagerCacheGate else { return parts.joined(separator: ", ") }
        switch originalState(for: activeID) {
        case .downloading:
            parts.append(String(localized: "Downloading full-resolution image"))
        case .failed:
            parts.append(String(localized: "Full-resolution download failed"))
        case .expired:
            parts.append(String(localized: "Media expired"))
        case .idle, .ready:
            break
        }
        return parts.joined(separator: ", ")
    }

    private func gridTileAccessibilityLabel(
        index: Int,
        state: MumboOriginalDownloadState
    ) -> String {
        if state.isExpired {
            return "Photo \(index + 1) of \(attachmentIDs.count), \(String(localized: "Media expired"))"
        }
        var parts = ["Photo \(index + 1) of \(attachmentIDs.count)"]
        if attachmentIDs.indices.contains(index) {
            let attID = attachmentIDs[index]
            if isLivePhoto(for: attID) {
                parts.append(String(localized: "Live Photo"))
            }
            if isHDR(for: attID) {
                parts.append(String(localized: "HDR"))
            }
        }
        guard shouldUseEagerCacheGate else { return parts.joined(separator: ", ") }
        switch state {
        case .downloading:
            parts.append(String(localized: "Downloading full-resolution image"))
        case .failed:
            parts.append(String(localized: "Full-resolution download failed"))
        case .expired:
            parts.append(String(localized: "Media expired"))
        case .idle, .ready:
            break
        }
        return parts.joined(separator: ", ")
    }

    private func quickLookAccessibilityHint(for attachmentID: String) -> String {
        if isExpired(for: attachmentID) {
            return ""
        }
        if shouldUseEagerCacheGate {
            switch originalState(for: attachmentID) {
            case .downloading:
                return String(localized: "Downloading full-resolution image")
            case .idle, .failed:
                return String(localized: "Activate to retry downloading full-resolution image")
            case .expired:
                return ""
            case .ready:
                break
            }
        }
        if isLivePhoto(for: attachmentID) {
            #if os(macOS)
            return String(localized: "Hover to play Live Photo")
            #else
            return String(localized: "Hold to play Live Photo")
            #endif
        }
        #if os(macOS)
        return "Click or press Space to open in Quick Look"
        #else
        return "Double-tap to open in Quick Look"
        #endif
    }

    private func triggerSelectionHaptic() {
        #if os(iOS)
        Task { @MainActor in
            let feedback = PlatformSelectionFeedback()
            feedback.prepare()
            feedback.selectionChanged()
        }
        #endif
    }
}

private struct PhotoStackGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let overPhoto: Bool

    func body(content: Content) -> some View {
        if overPhoto {
            content
                .background {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(Color.black.opacity(0.42), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
                }
                .shadow(color: .black.opacity(0.24), radius: 4, y: 1)
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, macOS 26.0, *) {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .shadow(
                        color: .black.opacity(colorScheme == .light ? 0.12 : 0.25),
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
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    colorScheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.16),
                    lineWidth: 0.75
                )
            )
            .shadow(
                color: .black.opacity(colorScheme == .light ? 0.10 : 0.25),
                radius: 4,
                y: 1
            )
    }
}

private struct PhotoStackGlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.44), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
            }
            .shadow(color: .black.opacity(0.26), radius: 4, y: 1)
    }
}

/// Samples a small bottom-corner patch of a chat image to fill the curved iMessage
/// bubble tail with an approximate matching gradient without cropping the image itself.
/// Bounded with an LRU cache and cleared on iOS memory warnings / session scope resets.
@MainActor
final class MumboImageCornerColorSampler {
    static let defaultMaxEntries = 256
    static let shared = MumboImageCornerColorSampler()

    private var cache: MumboBoundedLRUCache<String, [Color]>
    private var memoryWarningObserver: NSObjectProtocol?

    var capacity: Int { cache.capacity }
    var count: Int { cache.count }
    var hits: Int { cache.hits }
    var misses: Int { cache.misses }
    var evictions: Int { cache.evictions }

    init(maxEntries: Int = MumboImageCornerColorSampler.defaultMaxEntries) {
        self.cache = MumboBoundedLRUCache(capacity: maxEntries)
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

    func recordForTesting(_ colors: [Color], key: String) {
        cache.setValue(colors, for: key)
    }

    func cachedColors(for key: String) -> [Color]? {
        cache.value(for: key)
    }

    func handleMemoryWarning() {
        cache.removeAll()
    }

    func clearAll() {
        cache.removeAll()
    }

    func colors(for attachmentID: String, image: PlatformImage?, isPhysicalRight: Bool) -> [Color] {
        let key = "\(attachmentID)-\(isPhysicalRight ? "R" : "L")"
        if let cached = cache.value(for: key) {
            return cached
        }
        let fallback: [Color] = [
            Color.secondary.opacity(0.28),
            Color.secondary.opacity(0.38)
        ]
        guard let image, let cgImage = Self.cgImage(from: image), cgImage.width > 0, cgImage.height > 0 else {
            return fallback
        }
        let sampleW = min(16, cgImage.width)
        let sampleH = min(16, cgImage.height)
        let originX = isPhysicalRight ? (cgImage.width - sampleW) : 0
        // CGImage origin is top-left; sample the bottom edge corner.
        let originY = max(0, cgImage.height - sampleH)
        let cropRect = CGRect(x: originX, y: originY, width: sampleW, height: sampleH)
        guard let patch = cgImage.cropping(to: cropRect) else {
            return fallback
        }
        let topColor = Self.averageColor(of: patch, yStart: 0, yCount: max(1, sampleH / 2)) ?? fallback[0]
        let bottomColor = Self.averageColor(of: patch, yStart: sampleH / 2, yCount: max(1, sampleH - sampleH / 2)) ?? fallback[1]
        let result = [topColor, bottomColor]
        cache.setValue(result, for: key)
        return result
    }

    private static func cgImage(from image: PlatformImage) -> CGImage? {
        #if canImport(UIKit)
        return image.cgImage
        #elseif canImport(AppKit)
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return nil
        #endif
    }

    private static func averageColor(of image: CGImage, yStart: Int, yCount: Int) -> Color? {
        let w = image.width
        let h = yCount
        guard w > 0, h > 0,
              let cropped = image.cropping(to: CGRect(x: 0, y: yStart, width: w, height: h)) else {
            return nil
        }
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = Double(pixel[3]) / 255.0
        guard alpha > 0.01 else { return nil }
        let r = min(1.0, (Double(pixel[0]) / 255.0) / alpha)
        let g = min(1.0, (Double(pixel[1]) / 255.0) / alpha)
        let b = min(1.0, (Double(pixel[2]) / 255.0) / alpha)
        return Color(red: r, green: g, blue: b, opacity: max(0.85, alpha))
    }
}
