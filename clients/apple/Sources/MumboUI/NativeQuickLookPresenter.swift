import Foundation
import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
import Quartz
#elseif os(iOS)
import QuickLook
import UIKit
#endif

// MARK: - Shared Thumbnail Frame Store & Pure State Machine

/// Tracks live screen-space (macOS) or window-space (iOS) thumbnail frames and decoded preview
/// images keyed by `attachmentID`, enabling native Quick Look zoom/morph transitions.
@MainActor
public final class MumboQuickLookFrameStore: ObservableObject {
    private struct FrameResolverEntry {
        let owner: ObjectIdentifier?
        let fillsBounds: Bool
        let resolver: () -> CGRect?
    }

    private var frames: [String: CGRect] = [:]
    private var frameResolvers: [String: [FrameResolverEntry]] = [:]
    private var fallbackFrameResolvers: [String: [FrameResolverEntry]] = [:]
    private var images: [String: PlatformImage] = [:]

    public init() {}

    public func register(attachmentID: String, frame: CGRect, image: PlatformImage? = nil) {
        if Self.isValidFrame(frame) {
            frames[attachmentID] = frame
        }
        if let image {
            images[attachmentID] = image
        }
    }

    public func updateFrame(attachmentID: String, frame: CGRect) {
        if Self.isValidFrame(frame) {
            frames[attachmentID] = frame
        } else {
            frames.removeValue(forKey: attachmentID)
        }
    }

    public func setFrameResolver(attachmentID: String, resolver: (() -> CGRect)?) {
        var entries = frameResolvers[attachmentID] ?? []
        entries.removeAll { $0.owner == nil }
        if let resolver {
            entries.append(
                FrameResolverEntry(owner: nil, fillsBounds: false, resolver: { resolver() })
            )
        }
        if entries.isEmpty {
            frameResolvers.removeValue(forKey: attachmentID)
        } else {
            frameResolvers[attachmentID] = entries
        }
    }

    public func setFrameResolver(
        attachmentID: String,
        owner: ObjectIdentifier,
        fillsBounds: Bool = false,
        resolver: @escaping () -> CGRect?
    ) {
        var entries = frameResolvers[attachmentID] ?? []
        entries.removeAll { $0.owner == owner }
        entries.append(
            FrameResolverEntry(owner: owner, fillsBounds: fillsBounds, resolver: resolver)
        )
        frameResolvers[attachmentID] = entries
    }

    public func setFallbackFrameResolver(attachmentID: String, resolver: (() -> CGRect)?) {
        var entries = fallbackFrameResolvers[attachmentID] ?? []
        entries.removeAll { $0.owner == nil }
        if let resolver {
            entries.append(
                FrameResolverEntry(owner: nil, fillsBounds: false, resolver: { resolver() })
            )
        }
        if entries.isEmpty {
            fallbackFrameResolvers.removeValue(forKey: attachmentID)
        } else {
            fallbackFrameResolvers[attachmentID] = entries
        }
    }

    public func setFallbackFrameResolver(
        attachmentID: String,
        owner: ObjectIdentifier,
        fillsBounds: Bool = false,
        resolver: @escaping () -> CGRect?
    ) {
        var entries = fallbackFrameResolvers[attachmentID] ?? []
        entries.removeAll { $0.owner == owner }
        entries.append(
            FrameResolverEntry(owner: owner, fillsBounds: fillsBounds, resolver: resolver)
        )
        fallbackFrameResolvers[attachmentID] = entries
    }

    public func updateImage(attachmentID: String, image: PlatformImage?) {
        if let image {
            images[attachmentID] = image
        } else {
            images.removeValue(forKey: attachmentID)
        }
    }

    public func unregister(owner: ObjectIdentifier) {
        for key in Array(frameResolvers.keys) {
            let hadOwner = frameResolvers[key]?.contains(where: { $0.owner == owner }) ?? false
            frameResolvers[key]?.removeAll { $0.owner == owner }
            if frameResolvers[key]?.isEmpty == true {
                frameResolvers.removeValue(forKey: key)
                if hadOwner {
                    frames.removeValue(forKey: key)
                }
            }
        }
        for key in Array(fallbackFrameResolvers.keys) {
            fallbackFrameResolvers[key]?.removeAll { $0.owner == owner }
            if fallbackFrameResolvers[key]?.isEmpty == true {
                fallbackFrameResolvers.removeValue(forKey: key)
            }
        }
    }

    public func unregister(attachmentID: String) {
        frames.removeValue(forKey: attachmentID)
        frameResolvers.removeValue(forKey: attachmentID)
        fallbackFrameResolvers.removeValue(forKey: attachmentID)
        images.removeValue(forKey: attachmentID)
    }

    public func frameEntry(for attachmentID: String) -> (rect: CGRect, fillsBounds: Bool) {
        var sawAlivePrimary = false
        var primaryFillsBounds = false

        if let primaries = frameResolvers[attachmentID] {
            for entry in primaries.reversed() {
                guard let live = entry.resolver() else { continue }
                if !sawAlivePrimary {
                    sawAlivePrimary = true
                    primaryFillsBounds = entry.fillsBounds
                }
                if Self.isValidFrame(live) {
                    return (live, entry.fillsBounds)
                }
            }
        }

        if let fallbacks = fallbackFrameResolvers[attachmentID] {
            for entry in fallbacks.reversed() {
                guard let live = entry.resolver() else { continue }
                if Self.isValidFrame(live) {
                    return (live, entry.fillsBounds)
                }
            }
        }

        if sawAlivePrimary {
            return (.zero, primaryFillsBounds)
        }

        guard let rect = frames[attachmentID], Self.isValidFrame(rect) else {
            return (.zero, false)
        }
        return (rect, false)
    }

    public func frame(for attachmentID: String) -> CGRect {
        frameEntry(for: attachmentID).rect
    }

    public func image(for attachmentID: String) -> PlatformImage? {
        images[attachmentID]
    }

    public func clearAll() {
        frames.removeAll()
        frameResolvers.removeAll()
        fallbackFrameResolvers.removeAll()
        images.removeAll()
    }

    public var registeredAttachmentIDs: Set<String> {
        Set(frames.keys)
            .union(frameResolvers.keys)
            .union(fallbackFrameResolvers.keys)
            .union(images.keys)
    }

    private static func isValidFrame(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width > 0
            && rect.size.height > 0
    }
}

/// Pure, offline-testable state machine governing in-app Quick Look presentation lifecycle,
/// monotonic async-fetch generations, Spacebar/Esc gating, and sibling arrow stepping.
public struct MumboQuickLookStateMachine: Equatable, Sendable {
    public enum SpacebarAction: Equatable, Sendable {
        case ignored
        case close
        case open(attachmentID: String)
    }

    public private(set) var isOpen: Bool = false
    public private(set) var attachmentIDs: [String] = []
    public private(set) var currentIndex: Int = 0
    public private(set) var requestGeneration: UInt64 = 0
    public private(set) var hoveredAttachmentID: String?
    public private(set) var selectedAttachmentID: String?

    public init() {}

    public var currentAttachmentID: String? {
        guard attachmentIDs.indices.contains(currentIndex) else { return nil }
        return attachmentIDs[currentIndex]
    }

    public mutating func setHovered(_ attachmentID: String?) {
        hoveredAttachmentID = attachmentID
    }

    public mutating func clearHoveredIfMatching(_ attachmentID: String) {
        if hoveredAttachmentID == attachmentID {
            hoveredAttachmentID = nil
        }
    }

    public mutating func setSelected(_ attachmentID: String?) {
        selectedAttachmentID = attachmentID
    }

    /// Starts a new presentation session, returning a monotonic generation token that guards
    /// async `.original` image downloads against reopening a dismissed or replaced panel.
    @discardableResult
    public mutating func beginOpen(attachmentIDs: [String], initialIndex: Int) -> UInt64? {
        guard !attachmentIDs.isEmpty else { return nil }
        requestGeneration &+= 1
        self.attachmentIDs = attachmentIDs
        self.currentIndex = max(0, min(initialIndex, attachmentIDs.count - 1))
        self.isOpen = true
        self.selectedAttachmentID = attachmentIDs[self.currentIndex]
        return requestGeneration
    }

    /// Returns `true` only when `generation` matches the currently open session.
    public func shouldApplyAsyncResult(for generation: UInt64) -> Bool {
        isOpen && generation == requestGeneration
    }

    /// Closes the active session and invalidates all in-flight async fetch tokens.
    public mutating func close() {
        requestGeneration &+= 1
        isOpen = false
        attachmentIDs = []
        currentIndex = 0
    }

    /// Resets session and hover/selection state on channel switch.
    public mutating func resetForChannelSwitch() {
        close()
        hoveredAttachmentID = nil
        selectedAttachmentID = nil
    }

    /// Steps the current item index by `delta`, clamped to `[0, count - 1]`.
    /// Returns the new index when changed, or `nil` when closed or already at a boundary.
    @discardableResult
    public mutating func step(by delta: Int) -> Int? {
        guard isOpen, !attachmentIDs.isEmpty else { return nil }
        let next = max(0, min(currentIndex + delta, attachmentIDs.count - 1))
        guard next != currentIndex else { return nil }
        currentIndex = next
        selectedAttachmentID = attachmentIDs[next]
        return next
    }

    /// Syncs the tracked index with the native panel when AppKit/UIKit advances the preview item.
    public mutating func syncCurrentIndex(_ index: Int) {
        guard isOpen, !attachmentIDs.isEmpty else { return }
        let clamped = max(0, min(index, attachmentIDs.count - 1))
        currentIndex = clamped
        selectedAttachmentID = attachmentIDs[clamped]
    }

    /// Resolves Spacebar intent while strictly refusing to hijack typing inside focused text inputs.
    public func spacebarAction(
        isComposerFocused: Bool,
        isOtherTextInputFocused: Bool = false,
        fallbackAttachmentID: String? = nil
    ) -> SpacebarAction {
        guard !isComposerFocused, !isOtherTextInputFocused else {
            return .ignored
        }
        if isOpen {
            return .close
        }
        if let targetID = hoveredAttachmentID ?? selectedAttachmentID ?? fallbackAttachmentID {
            return .open(attachmentID: targetID)
        }
        return .ignored
    }

    /// Returns `true` when Escape should be consumed to close the active Quick Look panel.
    public func shouldCloseOnEscape() -> Bool {
        isOpen
    }
}

// MARK: - Thumbnail Frame Probe (Zero Hit-Testing)

/// Background probe attached to `ImageAttachmentCardView` that records its real native screen
/// (macOS) or window (iOS) bounds into `MumboQuickLookFrameStore` for smooth zoom transitions.
struct QuickLookThumbnailFrameProbe {
    let attachmentID: String
    let frameStore: MumboQuickLookFrameStore
    var additionalAttachmentIDs: [String] = []
    var fillsBounds: Bool = false
}

#if os(macOS)
extension QuickLookThumbnailFrameProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> FrameProbeNSView {
        let view = FrameProbeNSView()
        bind(view)
        return view
    }

    func updateNSView(_ nsView: FrameProbeNSView, context: Context) {
        bind(nsView)
        nsView.reportFrame()
    }

    @MainActor
    private func bind(_ nsView: FrameProbeNSView) {
        if let previousStore = nsView.frameStore, previousStore !== frameStore {
            previousStore.unregister(owner: nsView.ownerID)
        }
        nsView.frameStore = frameStore
        frameStore.unregister(owner: nsView.ownerID)

        let currentID = attachmentID
        let store = frameStore
        nsView.onFrameChange = { [weak store] rect in
            store?.updateFrame(attachmentID: currentID, frame: rect)
        }
        let resolver: () -> CGRect? = { [weak nsView] in
            nsView?.liveScreenRect()
        }
        frameStore.setFrameResolver(
            attachmentID: currentID,
            owner: nsView.ownerID,
            fillsBounds: fillsBounds,
            resolver: resolver
        )
        for extraID in additionalAttachmentIDs {
            frameStore.setFallbackFrameResolver(
                attachmentID: extraID,
                owner: nsView.ownerID,
                fillsBounds: fillsBounds,
                resolver: resolver
            )
        }
    }

    static func dismantleNSView(_ nsView: FrameProbeNSView, coordinator: ()) {
        nsView.onFrameChange = nil
        nsView.frameStore?.unregister(owner: nsView.ownerID)
        nsView.frameStore = nil
    }
}

final class FrameProbeNSView: NSView {
    weak var frameStore: MumboQuickLookFrameStore?
    var onFrameChange: ((CGRect) -> Void)?

    var ownerID: ObjectIdentifier {
        ObjectIdentifier(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        reportFrame()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportFrame()
    }

    func liveScreenRect() -> CGRect? {
        guard let window else {
            return nil
        }
        guard window.isVisible, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let windowRect = convert(bounds, to: nil)
        var clipWindowRect = window.contentLayoutRect
        if let clipView = enclosingScrollView?.contentView {
            let clipInWindow = clipView.convert(clipView.bounds, to: nil)
            if !clipInWindow.isNull && clipInWindow.width > 0 && clipInWindow.height > 0 {
                clipWindowRect = clipWindowRect.intersection(clipInWindow)
            }
        }
        let visibleInWindow = windowRect.intersection(clipWindowRect)
        guard !visibleInWindow.isNull, visibleInWindow.width > 1, visibleInWindow.height > 1 else {
            return .zero
        }
        return window.convertToScreen(windowRect)
    }

    func currentScreenRect() -> CGRect {
        liveScreenRect() ?? .zero
    }

    func reportFrame() {
        onFrameChange?(currentScreenRect())
    }
}
#elseif os(iOS)
extension QuickLookThumbnailFrameProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> FrameProbeUIView {
        let view = FrameProbeUIView()
        view.isUserInteractionEnabled = false
        bind(view)
        return view
    }

    func updateUIView(_ uiView: FrameProbeUIView, context: Context) {
        bind(uiView)
        uiView.reportFrame()
    }

    @MainActor
    private func bind(_ uiView: FrameProbeUIView) {
        if let previousStore = uiView.frameStore, previousStore !== frameStore {
            previousStore.unregister(owner: uiView.ownerID)
        }
        uiView.frameStore = frameStore
        frameStore.unregister(owner: uiView.ownerID)

        let currentID = attachmentID
        let store = frameStore
        uiView.onFrameChange = { [weak store] rect in
            store?.updateFrame(attachmentID: currentID, frame: rect)
        }
        let resolver: () -> CGRect? = { [weak uiView] in
            uiView?.liveWindowRect()
        }
        frameStore.setFrameResolver(
            attachmentID: currentID,
            owner: uiView.ownerID,
            fillsBounds: fillsBounds,
            resolver: resolver
        )
        for extraID in additionalAttachmentIDs {
            frameStore.setFallbackFrameResolver(
                attachmentID: extraID,
                owner: uiView.ownerID,
                fillsBounds: fillsBounds,
                resolver: resolver
            )
        }
    }

    static func dismantleUIView(_ uiView: FrameProbeUIView, coordinator: ()) {
        uiView.onFrameChange = nil
        uiView.frameStore?.unregister(owner: uiView.ownerID)
        uiView.frameStore = nil
    }
}

final class FrameProbeUIView: UIView {
    weak var frameStore: MumboQuickLookFrameStore?
    var onFrameChange: ((CGRect) -> Void)?

    var ownerID: ObjectIdentifier {
        ObjectIdentifier(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportFrame()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportFrame()
    }

    func liveWindowRect() -> CGRect? {
        guard let window else {
            return nil
        }
        guard !isHidden, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let rect = convert(bounds, to: window)
        guard rect.intersects(window.bounds) else {
            return .zero
        }
        return rect
    }

    func currentWindowRect() -> CGRect {
        liveWindowRect() ?? .zero
    }

    func reportFrame() {
        onFrameChange?(currentWindowRect())
    }
}
#endif

// MARK: - macOS In-App Quartz.QLPreviewPanel Controller

#if os(macOS)
final class MacQuickLookPreviewItem: NSObject, QLPreviewItem {
    let attachmentID: String
    let orderIndex: Int
    let fileURL: URL
    let pixelSize: CGSize
    let transitionImage: PlatformImage?

    init(
        attachmentID: String,
        orderIndex: Int,
        fileURL: URL,
        pixelSize: CGSize = .zero,
        transitionImage: PlatformImage? = nil
    ) {
        self.attachmentID = attachmentID
        self.orderIndex = orderIndex
        self.fileURL = fileURL
        self.pixelSize = pixelSize
        self.transitionImage = transitionImage
        super.init()
    }

    var previewItemURL: URL! {
        fileURL
    }

    var previewItemTitle: String! {
        fileURL.lastPathComponent
    }
}

@MainActor
protocol MacQuickLookPanelPointerTarget: AnyObject {
    var qlDataSourceObject: AnyObject? { get set }
    var qlDelegateObject: AnyObject? { get set }
    func orderOutPanel()
    func updatePanelAfterPresent(selectIndex: Int)
    func currentPreviewIndex() -> Int?
    func reloadPreviewItemsOnly(preservingIndex index: Int?)
}

extension MacQuickLookPanelPointerTarget {
    func currentPreviewIndex() -> Int? { nil }
    func reloadPreviewItemsOnly(preservingIndex index: Int?) {}
}

extension QLPreviewPanel: MacQuickLookPanelPointerTarget {
    var qlDataSourceObject: AnyObject? {
        get { dataSource as AnyObject? }
        set { dataSource = newValue as? QLPreviewPanelDataSource }
    }

    var qlDelegateObject: AnyObject? {
        get { delegate as AnyObject? }
        set { delegate = newValue as? QLPreviewPanelDelegate }
    }

    func orderOutPanel() {
        orderOut(nil)
    }

    func updatePanelAfterPresent(selectIndex: Int) {
        reloadData()
        currentPreviewItemIndex = selectIndex
        makeKeyAndOrderFront(nil)
    }

    func currentPreviewIndex() -> Int? {
        currentPreviewItemIndex
    }

    func reloadPreviewItemsOnly(preservingIndex index: Int?) {
        reloadData()
        if let index {
            currentPreviewItemIndex = index
        }
    }
}

/// Manages an in-app `Quartz.QLPreviewPanel` session with panel-scoped `0600` temp files,
/// deterministic cleanup on close/replacement/channel-switch/`deinit`, thumbnail zoom/morph
/// transitions, Spacebar/Esc toggle, and Left/Right sibling navigation.
@MainActor
public final class MacQuickLookPanelController: NSObject, ObservableObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let defaultTransitionMaxLogicalSize = CGSize(width: 960, height: 720)
    public static let maxTransitionPixelDimension = 2048
    public static let minPanelContentSize = CGSize(width: 360, height: 280)
    public static let maxPanelScreenFraction: CGFloat = 0.78

    static func preferredPanelContentSize(
        pixelSize: CGSize,
        backingScale: CGFloat,
        visibleScreenSize: CGSize
    ) -> CGSize {
        let scale = max(1.0, backingScale.isFinite ? backingScale : 2.0)
        let screenW = (visibleScreenSize.width.isFinite && visibleScreenSize.width > 0) ? visibleScreenSize.width : 1440
        let screenH = (visibleScreenSize.height.isFinite && visibleScreenSize.height > 0) ? visibleScreenSize.height : 900
        let maxW = max(minPanelContentSize.width, floor(screenW * maxPanelScreenFraction))
        let maxH = max(minPanelContentSize.height, floor(screenH * maxPanelScreenFraction))

        guard pixelSize.width.isFinite, pixelSize.height.isFinite, pixelSize.width > 0, pixelSize.height > 0 else {
            return CGSize(width: min(640, maxW), height: min(480, maxH))
        }

        let logicalW = pixelSize.width / scale
        let logicalH = pixelSize.height / scale
        let fitScale = min(1.0, min(maxW / logicalW, maxH / logicalH))
        let targetW = ceil(logicalW * fitScale)
        let targetH = ceil(logicalH * fitScale)

        return CGSize(
            width: min(maxW, max(minPanelContentSize.width, targetW)),
            height: min(maxH, max(minPanelContentSize.height, targetH))
        )
    }

    private func applyPreferredPanelFrame(on panel: QLPreviewPanel, for item: MacQuickLookPreviewItem) {
        let visibleFrame = (anchorView?.window?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let contentSize = Self.preferredPanelContentSize(
            pixelSize: item.pixelSize,
            backingScale: resolvedBackingScale(),
            visibleScreenSize: visibleFrame.size
        )
        let rawWindowSize = panel.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
        let windowWidth = min(visibleFrame.width, rawWindowSize.width)
        let windowHeight = min(visibleFrame.height, rawWindowSize.height)
        let originX = visibleFrame.minX + floor((visibleFrame.width - windowWidth) / 2)
        let originY = visibleFrame.minY + floor((visibleFrame.height - windowHeight) / 2)
        let targetFrame = NSRect(x: originX, y: originY, width: windowWidth, height: windowHeight)
        panel.setFrame(targetFrame, display: panel.isVisible, animate: false)
    }

    @Published public private(set) var openingAttachmentID: String?
    @Published public private(set) var lastErrorMessage: String?

    public weak var frameStore: MumboQuickLookFrameStore?
    public var prefetchCache: AttachmentPrefetchCache?
    weak var anchorView: MacQuickLookAnchorNSView?
    var activePanelForTesting: (() -> MacQuickLookPanelPointerTarget?)?

    private var stateMachine = MumboQuickLookStateMachine()
    private var sessionExporter: MumboPreviewFileExporter?
    private var previewItems: [MacQuickLookPreviewItem] = []
    private var fetchTask: Task<Void, Never>?
    private var siblingTask: Task<Void, Never>?
    private var panelCloseObserver: NSObjectProtocol?
    private var localKeyMonitor: Any?
    private var ownsPanelControl = false

    public var isComposerFocusedProvider: (() -> Bool)?
    public var isTargetOpenAllowed: ((String) -> Bool)?
    public var onSpacebarOpenRequest: ((String) -> Void)?
    public var onStateChanged: ((Bool) -> Void)?

    public override convenience init() {
        self.init(prefetchCache: nil)
    }

    public init(prefetchCache: AttachmentPrefetchCache?) {
        self.prefetchCache = prefetchCache
        super.init()
    }

    deinit {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let panelCloseObserver {
            NotificationCenter.default.removeObserver(panelCloseObserver)
        }
        fetchTask?.cancel()
        siblingTask?.cancel()
        sessionExporter?.cleanup()
    }

    public var isOpen: Bool {
        stateMachine.isOpen
    }

    public var hoveredAttachmentID: String? {
        stateMachine.hoveredAttachmentID
    }

    public var selectedAttachmentID: String? {
        stateMachine.selectedAttachmentID
    }

    public func setHovered(_ attachmentID: String?) {
        stateMachine.setHovered(attachmentID)
    }

    public func clearHoveredIfMatching(_ attachmentID: String) {
        stateMachine.clearHoveredIfMatching(attachmentID)
    }

    public func setSelected(_ attachmentID: String?) {
        stateMachine.setSelected(attachmentID)
    }

    public enum LocalKeyAction: Equatable, Sendable {
        case passThrough
        case openSpacebarTarget(String)
        case blockedSpacebarTarget(String)
        case closePanel
        case stepPanel(Int)
    }

    /// Presents the in-app `QLPreviewPanel` for `attachmentIDs[initialIndex]`.
    /// When `targetID` already has its complete `.original` file cached locally in `prefetchCache`,
    /// the panel opens synchronously with zero network wait and includes all already-cached siblings
    /// immediately (loading any remaining uncached siblings in the background without blocking).
    /// When `requireCachedOriginal` is `true`, opening is blocked if `targetID`'s `.original` is
    /// not yet cached locally.
    public func present(
        attachmentIDs: [String],
        initialIndex: Int,
        metadataByID: [String: MumboAttachment],
        requireCachedOriginal: Bool = false,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) {
        guard attachmentIDs.indices.contains(initialIndex) else { return }

        let targetID = attachmentIDs[initialIndex]

        // Strict ready-cache gate: refuse to open empty/lagging panel when `.original` is not ready.
        if requireCachedOriginal {
            guard let cache = prefetchCache,
                  case let .ready(cachedURL) = cache.originalDownloadState(for: targetID) else {
                return
            }
            presentSynchronouslyFromCachedURL(
                cachedURL,
                targetID: targetID,
                attachmentIDs: attachmentIDs,
                initialIndex: initialIndex,
                metadataByID: metadataByID,
                loadData: loadData
            )
            return
        }

        // Zero-wait synchronous fast path when `.original` is already cached locally.
        if let cache = prefetchCache, let cachedURL = cache.cachedOriginalFileURL(for: targetID) {
            presentSynchronouslyFromCachedURL(
                cachedURL,
                targetID: targetID,
                attachmentIDs: attachmentIDs,
                initialIndex: initialIndex,
                metadataByID: metadataByID,
                loadData: loadData
            )
            return
        }

        // Deterministically close and clear any prior session (and its assign pointers / temp files)
        // before beginning a replacement fetch so a failed replacement never leaves a stale panel open.
        cleanupSession(closePanelIfOwned: true)

        let exporter = MumboPreviewFileExporter(
            registerTerminationObserver: true,
            cleanupOnDeinit: true
        )
        sessionExporter = exporter
        lastErrorMessage = nil
        openingAttachmentID = targetID

        guard let generation = stateMachine.beginOpen(
            attachmentIDs: attachmentIDs,
            initialIndex: initialIndex
        ) else {
            cleanupSession(closePanelIfOwned: true)
            return
        }
        onStateChanged?(true)

        let backingScale = resolvedBackingScale()

        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.stateMachine.shouldApplyAsyncResult(for: generation),
                   self.openingAttachmentID == targetID {
                    self.openingAttachmentID = nil
                }
            }

            do {
                // Pre-present gate prerequisite 1: complete `.original` file at `0600` on disk.
                let meta = metadataByID[targetID]
                let fileURL = try await self.resolveOriginalFileURL(
                    attachmentID: targetID,
                    metadata: meta,
                    exporter: exporter,
                    loadData: loadData
                )
                guard !Task.isCancelled, self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }

                // Pre-present gate prerequisites 2 & 3: true EXIF pixel `CGSize` and crisp `transitionImage`.
                let initialItem = self.buildPreviewItem(
                    attachmentID: targetID,
                    orderIndex: initialIndex,
                    fileURL: fileURL,
                    metadata: meta,
                    backingScale: backingScale
                )

                guard !Task.isCancelled, self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }

                // Preload already-cached siblings before the single initial `makeKeyAndOrderFront(nil)`.
                var initialItems: [MacQuickLookPreviewItem] = [initialItem]
                var uncachedSiblings: [(Int, String)] = []

                if attachmentIDs.count > 1, let cache = self.prefetchCache {
                    for (idx, attID) in attachmentIDs.enumerated() where idx != initialIndex {
                        if let cachedURL = cache.cachedOriginalFileURL(for: attID) {
                            let siblingItem = self.buildPreviewItem(
                                attachmentID: attID,
                                orderIndex: idx,
                                fileURL: cachedURL,
                                metadata: metadataByID[attID],
                                backingScale: backingScale
                            )
                            initialItems.append(siblingItem)
                        } else {
                            uncachedSiblings.append((idx, attID))
                        }
                    }
                } else if attachmentIDs.count > 1 {
                    for (idx, attID) in attachmentIDs.enumerated() where idx != initialIndex {
                        uncachedSiblings.append((idx, attID))
                    }
                }

                initialItems.sort { $0.orderIndex < $1.orderIndex }
                let selectedPreviewIndex = initialItems.firstIndex(where: { $0.attachmentID == targetID }) ?? 0

                self.previewItems = initialItems
                self.showSharedPanel(selectIndex: selectedPreviewIndex)

                if !uncachedSiblings.isEmpty {
                    self.loadSiblings(
                        uncachedSiblings: uncachedSiblings,
                        generation: generation,
                        exporter: exporter,
                        metadataByID: metadataByID,
                        backingScale: backingScale,
                        loadData: loadData
                    )
                }
            } catch is CancellationError {
                exporter.cleanup()
            } catch {
                guard self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                    exporter.cleanup()
                    return
                }
                self.lastErrorMessage = "Failed to open image: \(error.localizedDescription)"
                self.cleanupSession(closePanelIfOwned: true)
            }
        }
    }

    private func presentSynchronouslyFromCachedURL(
        _ cachedURL: URL,
        targetID: String,
        attachmentIDs: [String],
        initialIndex: Int,
        metadataByID: [String: MumboAttachment],
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) {
        cleanupSession(closePanelIfOwned: true)

        let exporter = MumboPreviewFileExporter(
            registerTerminationObserver: true,
            cleanupOnDeinit: true
        )
        sessionExporter = exporter
        lastErrorMessage = nil
        openingAttachmentID = nil

        guard let generation = stateMachine.beginOpen(
            attachmentIDs: attachmentIDs,
            initialIndex: initialIndex
        ) else {
            cleanupSession(closePanelIfOwned: true)
            return
        }
        onStateChanged?(true)

        let backingScale = resolvedBackingScale()
        let initialItem = buildPreviewItem(
            attachmentID: targetID,
            orderIndex: initialIndex,
            fileURL: cachedURL,
            metadata: metadataByID[targetID],
            backingScale: backingScale
        )

        var initialItems: [MacQuickLookPreviewItem] = [initialItem]
        var uncachedSiblings: [(Int, String)] = []

        if attachmentIDs.count > 1 {
            for (idx, attID) in attachmentIDs.enumerated() where idx != initialIndex {
                if let siblingURL = prefetchCache?.cachedOriginalFileURL(for: attID) {
                    initialItems.append(
                        buildPreviewItem(
                            attachmentID: attID,
                            orderIndex: idx,
                            fileURL: siblingURL,
                            metadata: metadataByID[attID],
                            backingScale: backingScale
                        )
                    )
                } else {
                    uncachedSiblings.append((idx, attID))
                }
            }
        }

        initialItems.sort { $0.orderIndex < $1.orderIndex }
        let selectedPreviewIndex = initialItems.firstIndex(where: { $0.attachmentID == targetID }) ?? 0

        previewItems = initialItems
        showSharedPanel(selectIndex: selectedPreviewIndex)

        if !uncachedSiblings.isEmpty {
            loadSiblings(
                uncachedSiblings: uncachedSiblings,
                generation: generation,
                exporter: exporter,
                metadataByID: metadataByID,
                backingScale: backingScale,
                loadData: loadData
            )
        }
    }

    /// Dismisses the active Quick Look panel and deterministically removes its scoped temp files.
    public func dismiss() {
        cleanupSession(closePanelIfOwned: true)
    }

    /// Dismisses any active preview, clears hover/selection state, and clears channel-scoped prefetch cache.
    public func resetForChannelSwitch() {
        cleanupSession(closePanelIfOwned: true)
        stateMachine.resetForChannelSwitch()
        prefetchCache?.clearForChannelSwitch()
    }

    /// Dismisses any active preview and clears the prefetch cache deterministically on server switch.
    public func clearPrefetchCacheForServerSwitch() {
        cleanupSession(closePanelIfOwned: true)
        stateMachine.resetForChannelSwitch()
        prefetchCache?.clearForServerSwitch()
    }

    func installKeyMonitorIfNeeded() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyDown(event)
        }
    }

    func removeKeyMonitor() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    static func resolveLocalKeyAction(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        ownsKeyWindow: Bool,
        panelIsKey: Bool,
        ownsPanelControl: Bool,
        isComposerFocused: Bool,
        isOtherTextInputFocused: Bool,
        hasMarkedText: Bool,
        stateMachine: MumboQuickLookStateMachine,
        isTargetAllowed: ((String) -> Bool)? = nil
    ) -> LocalKeyAction {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasModifiers = !flags.intersection([.command, .control, .option]).isEmpty
        guard !hasModifiers else { return .passThrough }
        guard ownsKeyWindow || panelIsKey else { return .passThrough }

        // Spacebar (keyCode 49)
        if keyCode == 49 {
            switch stateMachine.spacebarAction(
                isComposerFocused: isComposerFocused,
                isOtherTextInputFocused: isOtherTextInputFocused
            ) {
            case .ignored:
                return .passThrough
            case .close:
                return (panelIsKey || ownsPanelControl) ? .closePanel : .passThrough
            case let .open(attachmentID):
                if let isTargetAllowed, !isTargetAllowed(attachmentID) {
                    return .blockedSpacebarTarget(attachmentID)
                }
                return .openSpacebarTarget(attachmentID)
            }
        }

        // Escape (keyCode 53): never steal Esc from active IME composition in a focused text input.
        if keyCode == 53, stateMachine.shouldCloseOnEscape(), panelIsKey || ownsPanelControl {
            if !panelIsKey && hasMarkedText {
                return .passThrough
            }
            return .closePanel
        }

        // Left / Right arrows (keyCode 123 / 124): never hijack cursor movement while typing
        // in the composer or search field with a floating Quick Look panel open.
        if stateMachine.isOpen,
           panelIsKey || (ownsPanelControl && !isComposerFocused && !isOtherTextInputFocused) {
            if keyCode == 123 {
                return .stepPanel(-1)
            }
            if keyCode == 124 {
                return .stepPanel(1)
            }
        }

        return .passThrough
    }

    private func handleLocalKeyDown(_ event: NSEvent) -> NSEvent? {
        let keyWindow = NSApp.keyWindow
        let ownsKeyWindow = (anchorView?.window != nil && keyWindow === anchorView?.window)
        let panelExists = QLPreviewPanel.sharedPreviewPanelExists()
        let panelIsKey = panelExists
            && keyWindow === QLPreviewPanel.shared()
            && ownsPanelControl

        let firstResponder = keyWindow?.firstResponder
        let isOtherTextInput = (firstResponder is NSTextView) || (firstResponder is NSTextField)
        let isComposerFocused = isComposerFocusedProvider?() ?? false
        let hasMarkedText = (firstResponder as? NSTextView)?.hasMarkedText() ?? false

        let action = Self.resolveLocalKeyAction(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            ownsKeyWindow: ownsKeyWindow,
            panelIsKey: panelIsKey,
            ownsPanelControl: ownsPanelControl && panelExists,
            isComposerFocused: isComposerFocused,
            isOtherTextInputFocused: isOtherTextInput,
            hasMarkedText: hasMarkedText,
            stateMachine: stateMachine,
            isTargetAllowed: { [weak self] attachmentID in
                guard let self else { return false }
                if let cache = self.prefetchCache {
                    let gate = MumboQuickLookOpenGate.evaluate(
                        state: cache.originalDownloadState(for: attachmentID)
                    )
                    if !gate.isAllowed {
                        return false
                    }
                }
                if let isTargetOpenAllowed = self.isTargetOpenAllowed {
                    return isTargetOpenAllowed(attachmentID)
                }
                return true
            }
        )

        switch action {
        case .passThrough:
            return event
        case let .openSpacebarTarget(attachmentID):
            onSpacebarOpenRequest?(attachmentID)
            return nil
        case .blockedSpacebarTarget:
            return nil
        case .closePanel:
            dismiss()
            return nil
        case let .stepPanel(delta):
            guard panelExists else { return event }
            stepActivePanel(by: delta)
            return nil
        }
    }

    private func stepActivePanel(by delta: Int) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              !previewItems.isEmpty else { return }
        let current = panel.currentPreviewItemIndex
        let next = max(0, min(current + delta, previewItems.count - 1))
        guard next != current else { return }
        panel.currentPreviewItemIndex = next
        let item = previewItems[next]
        stateMachine.syncCurrentIndex(item.orderIndex)
    }

    private func showSharedPanel(selectIndex: Int) {
        if let testPanel = activePanelForTesting?() {
            testPanel.qlDataSourceObject = self
            testPanel.qlDelegateObject = self
            ownsPanelControl = true
            let safeIndex = previewItems.indices.contains(selectIndex) ? selectIndex : 0
            testPanel.updatePanelAfterPresent(selectIndex: safeIndex)
            return
        }
        guard let panel = QLPreviewPanel.shared() else { return }
        let hadAnchorWindow = (anchorView?.window != nil)
        var acquiredFirstResponder = false
        if let anchorView, let window = anchorView.window {
            if window.firstResponder === anchorView {
                acquiredFirstResponder = true
            } else {
                acquiredFirstResponder = window.makeFirstResponder(anchorView)
            }
        }

        panel.updateController()
        if !ownsPanelControl {
            guard !hadAnchorWindow || acquiredFirstResponder else {
                lastErrorMessage = "Could not acquire Quick Look panel control."
                cleanupSession(closePanelIfOwned: true)
                return
            }
            panel.dataSource = self
            panel.delegate = self
            ownsPanelControl = true
        }
        observePanelClose(panel)
        let safeIndex = previewItems.indices.contains(selectIndex) ? selectIndex : 0
        let selectedItem = previewItems.indices.contains(safeIndex) ? previewItems[safeIndex] : nil
        panel.reloadData()
        panel.currentPreviewItemIndex = safeIndex
        if let selectedItem {
            applyPreferredPanelFrame(on: panel, for: selectedItem)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func observePanelClose(_ panel: QLPreviewPanel) {
        if let panelCloseObserver {
            NotificationCenter.default.removeObserver(panelCloseObserver)
        }
        let closeGeneration = stateMachine.requestGeneration
        panelCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            // Defer teardown by one turn so AppKit's trailing `sourceFrameOnScreenFor` queries
            // during the close zoom animation still see live delegate pointers and previewItems.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.stateMachine.requestGeneration == closeGeneration else {
                        return
                    }
                    self.cleanupSession(closePanelIfOwned: false)
                }
            }
        }
    }

    private func resolvedBackingScale() -> CGFloat {
        let raw = anchorView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        return MumboRetinaDecodeTarget.normalizedScale(raw)
    }

    private func resolveOriginalFileURL(
        attachmentID: String,
        metadata: MumboAttachment?,
        exporter: MumboPreviewFileExporter,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) async throws -> URL {
        if let cache = prefetchCache {
            if let cachedURL = cache.cachedOriginalFileURL(for: attachmentID) {
                return cachedURL
            }
            switch try await cache.loadOriginalResult(
                attachmentID: attachmentID,
                metadata: metadata,
                loadData: loadData
            ) {
            case let .cached(storedURL):
                return storedURL
            case let .uncached(data):
                guard !Task.isCancelled else {
                    throw CancellationError()
                }
                return try exporter.exportPreviewData(
                    data,
                    preferredName: "mumbo-\(attachmentID)",
                    mimeType: metadata?.mimeType
                )
            case .cancelled:
                throw CancellationError()
            }
        }

        let data = try await loadData(attachmentID, .original)
        guard !Task.isCancelled else {
            throw CancellationError()
        }
        return try exporter.exportPreviewData(
            data,
            preferredName: "mumbo-\(attachmentID)",
            mimeType: metadata?.mimeType
        )
    }

    private func buildPreviewItem(
        attachmentID: String,
        orderIndex: Int,
        fileURL: URL,
        metadata: MumboAttachment?,
        backingScale: CGFloat
    ) -> MacQuickLookPreviewItem {
        let mimeType = metadata?.mimeType
        var pixelSize = prefetchCache?.cachedOriginalPixelSize(for: attachmentID)
            ?? MumboImageIODecoder.pixelDimensions(at: fileURL, mimeType: mimeType)
            ?? .zero
        if (pixelSize.width <= 0 || pixelSize.height <= 0),
           let metadata, metadata.width > 0, metadata.height > 0 {
            pixelSize = CGSize(width: metadata.width, height: metadata.height)
        }

        let transitionLogicalSize: CGSize
        if pixelSize.width > 0 && pixelSize.height > 0 {
            transitionLogicalSize = MumboImageAspectSizer.fittedSize(
                width: pixelSize.width,
                height: pixelSize.height,
                maxWidth: Self.defaultTransitionMaxLogicalSize.width,
                maxHeight: Self.defaultTransitionMaxLogicalSize.height
            )
        } else {
            transitionLogicalSize = Self.defaultTransitionMaxLogicalSize
        }
        let transitionMaxPixel = min(
            Self.maxTransitionPixelDimension,
            MumboRetinaDecodeTarget.maxPixelDimension(
                logicalSize: transitionLogicalSize,
                displayScale: backingScale
            )
        )

        var transitionImage: PlatformImage?
        if let cache = prefetchCache {
            transitionImage = cache.cachedTransitionImage(
                for: attachmentID,
                maxPixelSize: transitionMaxPixel,
                displayScale: backingScale
            )
        }
        if transitionImage == nil {
            transitionImage = MumboImageIODecoder.decodeThumbnail(
                at: fileURL,
                maxPixelSize: transitionMaxPixel,
                displayScale: backingScale,
                mimeType: mimeType
            )
            if let transitionImage {
                prefetchCache?.storeImage(
                    transitionImage,
                    attachmentID: attachmentID,
                    variant: .original,
                    maxPixelSize: transitionMaxPixel
                )
            }
        }
        if transitionImage == nil {
            transitionImage = frameStore?.image(for: attachmentID)
        }
        if let transitionImage {
            frameStore?.updateImage(attachmentID: attachmentID, image: transitionImage)
            if (pixelSize.width <= 0 || pixelSize.height <= 0),
               let inferred = MumboImageAspectSizer.pixelSize(of: transitionImage) {
                pixelSize = inferred
            }
        }

        return MacQuickLookPreviewItem(
            attachmentID: attachmentID,
            orderIndex: orderIndex,
            fileURL: fileURL,
            pixelSize: pixelSize,
            transitionImage: transitionImage
        )
    }

    static func fittedContentRect(
        pixelSize: CGSize,
        transitionImage: PlatformImage?,
        within containerSize: CGSize
    ) -> NSRect {
        guard containerSize.width.isFinite,
              containerSize.height.isFinite,
              containerSize.width > 0,
              containerSize.height > 0 else {
            return fittedTransitionContentRect(pixelSize: pixelSize, transitionImage: transitionImage)
        }
        let sourceSize: CGSize
        if pixelSize.width.isFinite, pixelSize.height.isFinite, pixelSize.width > 0, pixelSize.height > 0 {
            sourceSize = pixelSize
        } else if let transitionImage,
                  transitionImage.size.width.isFinite,
                  transitionImage.size.height.isFinite,
                  transitionImage.size.width > 0,
                  transitionImage.size.height > 0 {
            sourceSize = transitionImage.size
        } else {
            return NSRect(origin: .zero, size: containerSize)
        }
        let fitted = MumboImageAspectSizer.fittedSize(
            width: sourceSize.width,
            height: sourceSize.height,
            maxWidth: containerSize.width,
            maxHeight: containerSize.height
        )
        return NSRect(origin: .zero, size: fitted)
    }

    static func fittedScreenRect(
        pixelSize: CGSize,
        transitionImage: PlatformImage?,
        within containerFrame: NSRect
    ) -> NSRect {
        let fitted = fittedContentRect(
            pixelSize: pixelSize,
            transitionImage: transitionImage,
            within: containerFrame.size
        )
        guard fitted.width > 0, fitted.height > 0 else { return containerFrame }
        let originX = containerFrame.minX + (containerFrame.width - fitted.width) / 2
        let originY = containerFrame.minY + (containerFrame.height - fitted.height) / 2
        return NSRect(x: originX, y: originY, width: fitted.width, height: fitted.height)
    }

    static func fittedTransitionContentRect(
        pixelSize: CGSize,
        transitionImage: PlatformImage?
    ) -> NSRect {
        if let transitionImage,
           transitionImage.size.width.isFinite,
           transitionImage.size.height.isFinite,
           transitionImage.size.width > 0,
           transitionImage.size.height > 0 {
            return NSRect(origin: .zero, size: transitionImage.size)
        }
        guard pixelSize.width.isFinite,
              pixelSize.height.isFinite,
              pixelSize.width > 0,
              pixelSize.height > 0 else {
            return .zero
        }
        let fitted = MumboImageAspectSizer.fittedSize(
            width: pixelSize.width,
            height: pixelSize.height,
            maxWidth: defaultTransitionMaxLogicalSize.width,
            maxHeight: defaultTransitionMaxLogicalSize.height
        )
        return NSRect(origin: .zero, size: fitted)
    }

    private func loadSiblings(
        uncachedSiblings: [(Int, String)],
        generation: UInt64,
        exporter: MumboPreviewFileExporter,
        metadataByID: [String: MumboAttachment],
        backingScale: CGFloat,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) {
        siblingTask = Task { @MainActor [weak self] in
            var loadedBatch: [MacQuickLookPreviewItem] = []
            for (idx, attID) in uncachedSiblings {
                guard let self,
                      !Task.isCancelled,
                      self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                    return
                }
                guard let siblingURL = try? await self.resolveOriginalFileURL(
                    attachmentID: attID,
                    metadata: metadataByID[attID],
                    exporter: exporter,
                    loadData: loadData
                ),
                      !Task.isCancelled,
                      self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                    continue
                }

                let item = self.buildPreviewItem(
                    attachmentID: attID,
                    orderIndex: idx,
                    fileURL: siblingURL,
                    metadata: metadataByID[attID],
                    backingScale: backingScale
                )
                loadedBatch.append(item)
            }

            guard let self,
                  !loadedBatch.isEmpty,
                  !Task.isCancelled,
                  self.stateMachine.shouldApplyAsyncResult(for: generation) else {
                return
            }
            // Insert all newly fetched siblings in a single pass to prevent repeated reload flicker.
            self.insertSiblingItemsAndReload(loadedBatch)
        }
    }

    private func insertSiblingItemsAndReload(_ newItems: [MacQuickLookPreviewItem]) {
        guard !newItems.isEmpty else { return }

        let targetPanel: MacQuickLookPanelPointerTarget?
        if let testPanel = activePanelForTesting?() {
            targetPanel = testPanel
        } else if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            targetPanel = panel
        } else {
            return
        }
        guard let panel = targetPanel else { return }

        let currentIdx = panel.currentPreviewIndex()
        let activeAttachmentID = currentIdx.flatMap { idx in
            previewItems.indices.contains(idx) ? previewItems[idx].attachmentID : nil
        }

        let existingIDs = Set(previewItems.map(\.attachmentID))
        let uniqueNew = newItems.filter { !existingIDs.contains($0.attachmentID) }
        guard !uniqueNew.isEmpty else { return }

        previewItems.append(contentsOf: uniqueNew)
        previewItems.sort { $0.orderIndex < $1.orderIndex }

        let preservedIdx = activeAttachmentID.flatMap { activeID in
            previewItems.firstIndex(where: { $0.attachmentID == activeID })
        }
        panel.reloadPreviewItemsOnly(preservingIndex: preservedIdx)
        if let preservedIdx {
            stateMachine.syncCurrentIndex(previewItems[preservedIdx].orderIndex)
        }
    }

    func detachPanelPointers(on panel: MacQuickLookPanelPointerTarget, orderOut: Bool) {
        let dataSourceMatchesSelf = panel.qlDataSourceObject === self
        let delegateMatchesSelf = panel.qlDelegateObject === self
        let shouldOrderOut = orderOut && (ownsPanelControl || dataSourceMatchesSelf || delegateMatchesSelf)
        if shouldOrderOut {
            panel.orderOutPanel()
        }
        if dataSourceMatchesSelf {
            panel.qlDataSourceObject = nil
        }
        if delegateMatchesSelf {
            panel.qlDelegateObject = nil
        }
        ownsPanelControl = false
    }

    private func cleanupSession(closePanelIfOwned: Bool) {
        fetchTask?.cancel()
        fetchTask = nil
        siblingTask?.cancel()
        siblingTask = nil

        if let panelCloseObserver {
            NotificationCenter.default.removeObserver(panelCloseObserver)
            self.panelCloseObserver = nil
        }

        let wasOpen = stateMachine.isOpen
        stateMachine.close()
        openingAttachmentID = nil

        // Order out the panel FIRST while `previewItems`, `dataSource`, `delegate`, and
        // `frameStore` are still populated so macOS QLPreviewPanel zooms smoothly back into
        // the originating thumbnail before pointers and scoped temp files are torn down.
        // QLPreviewPanel.dataSource and delegate are `@property(assign)` (unsafe_unretained),
        // so ALWAYS nil any pointer referencing `self` even if `ownsPanelControl` was already cleared.
        if let testPanel = activePanelForTesting?() {
            detachPanelPointers(on: testPanel, orderOut: closePanelIfOwned)
        } else if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            detachPanelPointers(on: panel, orderOut: closePanelIfOwned)
        } else {
            ownsPanelControl = false
        }

        previewItems.removeAll()

        if let exporter = sessionExporter {
            sessionExporter = nil
            exporter.cleanup()
        }

        if wasOpen {
            onStateChanged?(false)
        }
    }

    // MARK: - QLPreviewPanel Control Handoff

    public override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    public override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
        ownsPanelControl = true
        observePanelClose(panel)
    }

    public override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        ownsPanelControl = false
        cleanupSession(closePanelIfOwned: false)
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            previewItems.count
        }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated {
            guard previewItems.indices.contains(index) else { return nil }
            return previewItems[index]
        }
    }

    static func aspectFillCroppedImage(_ image: NSImage, targetSize: CGSize) -> NSImage {
        guard targetSize.width.isFinite,
              targetSize.height.isFinite,
              targetSize.width > 0,
              targetSize.height > 0,
              image.size.width.isFinite,
              image.size.height.isFinite,
              image.size.width > 0,
              image.size.height > 0 else {
            return image
        }
        let srcW = image.size.width
        let srcH = image.size.height
        let scale = max(targetSize.width / srcW, targetSize.height / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawRect = NSRect(
            x: (targetSize.width - drawW) / 2,
            y: (targetSize.height - drawH) / 2,
            width: drawW,
            height: drawH
        )
        let result = NSImage(size: targetSize)
        result.lockFocus()
        defer { result.unlockFocus() }
        image.draw(
            in: drawRect,
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1.0
        )
        return result
    }

    // MARK: - QLPreviewPanelDelegate

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        MainActor.assumeIsolated {
            guard let qlItem = item as? MacQuickLookPreviewItem,
                  let frameStore else {
                return .zero
            }
            let entry = frameStore.frameEntry(for: qlItem.attachmentID)
            guard entry.rect.width > 0 && entry.rect.height > 0 else {
                return .zero
            }
            if entry.fillsBounds {
                return entry.rect
            }
            let image = qlItem.transitionImage ?? frameStore.image(for: qlItem.attachmentID)
            return Self.fittedScreenRect(
                pixelSize: qlItem.pixelSize,
                transitionImage: image,
                within: entry.rect
            )
        }
    }

    nonisolated public func previewPanel(
        _ panel: QLPreviewPanel!,
        transitionImageFor item: QLPreviewItem!,
        contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        MainActor.assumeIsolated {
            guard let qlItem = item as? MacQuickLookPreviewItem else {
                return nil
            }
            let image = qlItem.transitionImage ?? frameStore?.image(for: qlItem.attachmentID)
            let entry = frameStore?.frameEntry(for: qlItem.attachmentID) ?? (rect: .zero, fillsBounds: false)
            if entry.rect.width > 0 && entry.rect.height > 0 {
                let targetRect: NSRect
                if entry.fillsBounds {
                    targetRect = entry.rect
                } else {
                    targetRect = Self.fittedScreenRect(
                        pixelSize: qlItem.pixelSize,
                        transitionImage: image,
                        within: entry.rect
                    )
                }
                let targetSize = targetRect.size
                if let contentRect, targetSize.width > 0 && targetSize.height > 0 {
                    contentRect.pointee = NSRect(origin: .zero, size: targetSize)
                }
                if let image, targetSize.width > 0 && targetSize.height > 0 {
                    if entry.fillsBounds {
                        return Self.aspectFillCroppedImage(image, targetSize: targetSize)
                    }
                    let sized = NSImage(size: targetSize)
                    for rep in image.representations {
                        sized.addRepresentation(rep)
                    }
                    return sized
                }
                return image
            }
            if let contentRect {
                let resolvedRect = Self.fittedTransitionContentRect(
                    pixelSize: qlItem.pixelSize,
                    transitionImage: image
                )
                if resolvedRect.width > 0 && resolvedRect.height > 0 {
                    contentRect.pointee = resolvedRect
                }
            }
            return image
        }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard let event, event.type == .keyDown else { return false }
            if event.keyCode == 49 || event.keyCode == 53 {
                dismiss()
                return true
            }
            if event.keyCode == 123 {
                stepActivePanel(by: -1)
                return true
            }
            if event.keyCode == 124 {
                stepActivePanel(by: 1)
                return true
            }
            return false
        }
    }
}

/// Invisible responder-chain anchor hosting `MacQuickLookPanelController` inside `MessagesView`.
struct MacQuickLookAnchorView: NSViewRepresentable {
    let controller: MacQuickLookPanelController
    let frameStore: MumboQuickLookFrameStore
    let isComposerFocused: Bool
    let onSpacebarOpen: (String) -> Void

    func makeNSView(context: Context) -> MacQuickLookAnchorNSView {
        let view = MacQuickLookAnchorNSView()
        view.controller = controller
        controller.anchorView = view
        controller.frameStore = frameStore
        controller.isComposerFocusedProvider = { context.coordinator.isComposerFocused }
        controller.onSpacebarOpenRequest = { id in context.coordinator.onSpacebarOpen(id) }
        controller.installKeyMonitorIfNeeded()
        return view
    }

    func updateNSView(_ nsView: MacQuickLookAnchorNSView, context: Context) {
        context.coordinator.isComposerFocused = isComposerFocused
        context.coordinator.onSpacebarOpen = onSpacebarOpen
        nsView.controller = controller
        controller.anchorView = nsView
        controller.frameStore = frameStore
        controller.installKeyMonitorIfNeeded()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isComposerFocused: isComposerFocused, onSpacebarOpen: onSpacebarOpen)
    }

    static func dismantleNSView(_ nsView: MacQuickLookAnchorNSView, coordinator: Coordinator) {
        nsView.controller?.removeKeyMonitor()
        nsView.controller?.dismiss()
        nsView.controller?.anchorView = nil
        nsView.controller = nil
    }

    final class Coordinator {
        var isComposerFocused: Bool
        var onSpacebarOpen: (String) -> Void

        init(isComposerFocused: Bool, onSpacebarOpen: @escaping (String) -> Void) {
            self.isComposerFocused = isComposerFocused
            self.onSpacebarOpen = onSpacebarOpen
        }
    }
}

final class MacQuickLookAnchorNSView: NSView {
    weak var controller: MacQuickLookPanelController?

    override var acceptsFirstResponder: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        controller != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        controller?.beginPreviewPanelControl(panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        controller?.endPreviewPanelControl(panel)
    }
}
#endif

// MARK: - QuickLook Transition Geometry

/// Pure, offline-testable geometry for the thumbnail ⇄ full-screen zoom transition.
enum MumboQuickLookTransitionGeometry {
    /// Rect the visible photo occupies inside its thumbnail container. Aspect-filled cards
    /// cover the whole container; a single image is centred at its own aspect ratio.
    static func sourceFrame(container: CGRect, pixelSize: CGSize?, fillsContainer: Bool) -> CGRect {
        guard !fillsContainer,
              let pixelSize,
              pixelSize.width > 0, pixelSize.height > 0,
              container.width > 0, container.height > 0 else {
            return container
        }
        let scale = min(container.width / pixelSize.width, container.height / pixelSize.height)
        let size = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        return CGRect(
            x: container.midX - size.width / 2,
            y: container.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Centred part of an image that an aspect-filled card of `cardSize` shows.
    static func visibleCrop(imageSize: CGSize, cardSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              cardSize.width > 0, cardSize.height > 0 else {
            return CGRect(origin: .zero, size: imageSize)
        }
        let scale = min(imageSize.width / cardSize.width, imageSize.height / cardSize.height)
        let size = CGSize(width: cardSize.width * scale, height: cardSize.height * scale)
        return CGRect(
            x: (imageSize.width - size.width) / 2,
            y: (imageSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Avoids redrawing the transition image when aspect ratios already match up to float rounding.
    static func needsCrop(cropSize: CGSize, imageSize: CGSize) -> Bool {
        abs(cropSize.width - imageSize.width) > 0.5 || abs(cropSize.height - imageSize.height) > 0.5
    }

    /// Prefers the live thumbnail frame. The frame captured on open is the fallback, because
    /// covered rows unregister theirs; it is stale once the window has been resized.
    static func container(
        live: CGRect,
        captured: CGRect?,
        windowSize: CGSize,
        capturedWindowSize: CGSize
    ) -> CGRect? {
        if !live.isEmpty { return live }
        guard let captured, !captured.isEmpty, windowSize == capturedWindowSize else { return nil }
        return captured
    }
}

// MARK: - iOS In-App QuickLook Presenter with Zoom Transition Hooks

#if os(iOS)
public struct NativeQuickLookSession: Identifiable, Equatable {
    public let id = UUID()
    public let items: [NativeQuickLookItem]
    public let initialIndex: Int
    /// `true` when the thumbnails are aspect-filled cards (photo stack / grid tiles).
    public let fillsSourceFrame: Bool

    public init(items: [NativeQuickLookItem], initialIndex: Int = 0, fillsSourceFrame: Bool = false) {
        self.items = items
        self.fillsSourceFrame = fillsSourceFrame
        self.initialIndex = max(0, min(initialIndex, max(0, items.count - 1)))
    }
}

public struct NativeQuickLookItem: Equatable, Sendable {
    public let attachmentID: String
    public let fileURL: URL
    public let pixelSize: CGSize?

    public init(
        attachmentID: String,
        fileURL: URL,
        pixelSize: CGSize? = nil
    ) {
        self.attachmentID = attachmentID
        self.fileURL = fileURL
        self.pixelSize = pixelSize
    }
}

private final class IOSQuickLookPreviewItem: NSObject, QLPreviewItem {
    let attachmentID: String
    let fileURL: URL
    let pixelSize: CGSize?

    init(attachmentID: String, fileURL: URL, pixelSize: CGSize? = nil) {
        self.attachmentID = attachmentID
        self.fileURL = fileURL
        self.pixelSize = pixelSize
        super.init()
    }

    var previewItemURL: URL? {
        fileURL
    }
}

/// Presents `QLPreviewController` directly from an invisible host view controller.
///
/// QuickLook only runs its thumbnail zoom transition when it is itself the presented
/// controller, so it must not be wrapped in a SwiftUI cover or a navigation controller.
struct NativeQuickLookPresenter: UIViewControllerRepresentable {
    let session: NativeQuickLookSession?
    let frameStore: MumboQuickLookFrameStore
    let onDismiss: (NativeQuickLookSession.ID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> HostViewController {
        let host = HostViewController()
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.onDidAppear = { [weak coordinator = context.coordinator, weak host] in
            guard let host else { return }
            coordinator?.presentIfNeeded(from: host)
        }
        return host
    }

    func updateUIViewController(_ host: HostViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.frameStore = frameStore
        coordinator.onDismiss = onDismiss
        coordinator.requestedSession = session
        // Presenting changes SwiftUI state on failure, so leave the current view update first.
        DispatchQueue.main.async { [weak coordinator, weak host] in
            guard let coordinator, let host else { return }
            coordinator.synchronize(with: host)
        }
    }

    static func dismantleUIViewController(_ host: HostViewController, coordinator: Coordinator) {
        host.onDidAppear = nil
        coordinator.requestedSession = nil
        DispatchQueue.main.async {
            coordinator.synchronize(with: host)
        }
    }

    final class HostViewController: UIViewController {
        var onDidAppear: (() -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onDidAppear?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        var requestedSession: NativeQuickLookSession?
        var frameStore: MumboQuickLookFrameStore?
        var onDismiss: ((NativeQuickLookSession.ID) -> Void)?

        private var activeSession: NativeQuickLookSession?
        private var previewController: QLPreviewController?
        private weak var host: UIViewController?
        private weak var sourceWindow: UIWindow?
        private var capturedFrames: [String: CGRect] = [:]
        private var capturedWindowSize: CGSize = .zero
        private var transitionImages: [String: UIImage] = [:]

        func synchronize(with host: UIViewController) {
            if let activeSession, activeSession.id != requestedSession?.id {
                guard let previewController, previewController.presentingViewController != nil else {
                    finish(activeSession.id)
                    presentIfNeeded(from: host)
                    return
                }
                guard !previewController.isBeingDismissed else { return }
                previewController.dismiss(animated: host.viewIfLoaded?.window != nil) { [weak self, weak host] in
                    guard let self else { return }
                    self.finish(activeSession.id)
                    if let host {
                        self.presentIfNeeded(from: host)
                    }
                }
                return
            }
            presentIfNeeded(from: host)
        }

        func presentIfNeeded(from host: UIViewController) {
            guard activeSession == nil,
                  let session = requestedSession,
                  let window = host.viewIfLoaded?.window else {
                return
            }
            activeSession = session
            self.host = host
            sourceWindow = window
            capturedWindowSize = window.bounds.size
            capturedFrames = [:]
            for item in session.items {
                if let frame = frameStore?.frame(for: item.attachmentID), !frame.isEmpty {
                    capturedFrames[item.attachmentID] = frame
                }
            }

            let controller = QLPreviewController()
            controller.dataSource = self
            controller.delegate = self
            if session.items.indices.contains(session.initialIndex) {
                controller.currentPreviewItemIndex = session.initialIndex
            }
            previewController = controller
            host.present(controller, animated: true)
            // UIKit refuses silently when another presentation is in progress.
            if controller.presentingViewController == nil {
                finish(session.id)
            }
        }

        /// Runs once per session, whichever of the dismissal paths gets here first.
        private func finish(_ sessionID: NativeQuickLookSession.ID) {
            guard activeSession?.id == sessionID else { return }
            activeSession = nil
            previewController = nil
            sourceWindow = nil
            capturedFrames.removeAll()
            transitionImages.removeAll()
            if requestedSession?.id == sessionID {
                requestedSession = nil
            }
            onDismiss?(sessionID)
        }

        private func thumbnailContainer(for attachmentID: String) -> CGRect? {
            guard let sourceWindow else { return nil }
            return MumboQuickLookTransitionGeometry.container(
                live: frameStore?.frame(for: attachmentID) ?? .zero,
                captured: capturedFrames[attachmentID],
                windowSize: sourceWindow.bounds.size,
                capturedWindowSize: capturedWindowSize
            )
        }

        private func pixelSize(of item: IOSQuickLookPreviewItem) -> CGSize? {
            item.pixelSize ?? MumboImageIODecoder.pixelDimensions(at: item.fileURL)
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            activeSession?.items.count ?? 0
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            guard let items = activeSession?.items, items.indices.contains(index) else {
                return IOSQuickLookPreviewItem(attachmentID: "", fileURL: URL(fileURLWithPath: "/dev/null"))
            }
            let entry = items[index]
            return IOSQuickLookPreviewItem(
                attachmentID: entry.attachmentID,
                fileURL: entry.fileURL,
                pixelSize: entry.pixelSize
            )
        }

        func previewController(
            _ controller: QLPreviewController,
            frameFor item: QLPreviewItem,
            inSourceView view: AutoreleasingUnsafeMutablePointer<UIView?>
        ) -> CGRect {
            guard let qlItem = item as? IOSQuickLookPreviewItem,
                  let sourceWindow,
                  let container = thumbnailContainer(for: qlItem.attachmentID) else {
                return .zero
            }
            view.pointee = sourceWindow
            return MumboQuickLookTransitionGeometry.sourceFrame(
                container: container,
                pixelSize: pixelSize(of: qlItem),
                fillsContainer: activeSession?.fillsSourceFrame ?? false
            )
        }

        func previewController(
            _ controller: QLPreviewController,
            transitionImageFor item: QLPreviewItem,
            contentRect: UnsafeMutablePointer<CGRect>
        ) -> UIImage? {
            guard let qlItem = item as? IOSQuickLookPreviewItem,
                  let image = transitionImage(for: qlItem, displayScale: controller.traitCollection.displayScale),
                  image.size.width > 0, image.size.height > 0 else {
                return nil
            }
            contentRect.pointee = CGRect(origin: .zero, size: image.size)
            return image
        }

        private func transitionImage(for item: IOSQuickLookPreviewItem, displayScale: CGFloat) -> UIImage? {
            if let cached = transitionImages[item.attachmentID] {
                return cached
            }
            let scale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
            let boundsSize = sourceWindow?.bounds.size ?? CGSize(width: 430, height: 932)
            let fitted = pixelSize(of: item).map {
                MumboImageAspectSizer.fittedSize(
                    width: $0.width,
                    height: $0.height,
                    maxWidth: max(1, boundsSize.width),
                    maxHeight: max(1, boundsSize.height)
                )
            } ?? boundsSize
            let maxPixel = min(
                2048,
                MumboRetinaDecodeTarget.maxPixelDimension(logicalSize: fitted, displayScale: scale)
            )
            let decoded = MumboImageIODecoder.decodeThumbnail(
                at: item.fileURL,
                maxPixelSize: maxPixel,
                displayScale: scale
            ) ?? frameStore?.image(for: item.attachmentID)
            guard var image = decoded else { return nil }
            if activeSession?.fillsSourceFrame == true,
               let container = thumbnailContainer(for: item.attachmentID) {
                image = Self.cropped(image, toCardOf: container.size)
            }
            transitionImages[item.attachmentID] = image
            return image
        }

        private static func cropped(_ image: UIImage, toCardOf cardSize: CGSize) -> UIImage {
            let crop = MumboQuickLookTransitionGeometry.visibleCrop(imageSize: image.size, cardSize: cardSize)
            guard crop.width >= 1,
                  crop.height >= 1,
                  MumboQuickLookTransitionGeometry.needsCrop(cropSize: crop.size, imageSize: image.size) else {
                return image
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            return UIGraphicsImageRenderer(size: crop.size, format: format).image { _ in
                image.draw(at: CGPoint(x: -crop.minX, y: -crop.minY))
            }
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            guard controller === previewController, let activeSession else { return }
            finish(activeSession.id)
            // A different photo may have been requested while this one was closing.
            if let host {
                presentIfNeeded(from: host)
            }
        }
    }
}
#endif
