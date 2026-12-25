import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Persistent control-plane + live LiveKit chat view with sender grouping, sticky headers,
/// 24pt bottom-lock auto-scroll, optimistic send / `Not sent` retry, cross-channel PM cards,
/// system-event pills, restricted Markdown + safe auto-links, and image attachment gallery.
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
    public let onClearDirectMessageTarget: (() -> Void)?
    public let onLoadMoreHistory: (() async -> Void)?
    public let onSendMessage: (String) async -> Bool
    public let onSendMessageWithAttachments: ((String, [String]) async -> Bool)?
    public let onSendDirectMessage: ((DirectMessageTarget, String, [String]) async -> Bool)?
    public let onRetryMessage: ((MumboChatMessage) async -> Bool)?
    public let onUploadImage: ((Data, String, String, String?) async throws -> MumboAttachment)?
    public let onLoadAttachmentData: ((String, MumboAttachmentVariant) async throws -> Data)?
    public let onCleanupGalleryPreviews: (() -> Void)?

    @State private var draftText: String = ""
    @State private var isSending: Bool = false
    @State private var isLockedToBottom: Bool = true
    @State private var hasUnseenBelow: Bool = false
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var attachmentQueue = MumboPendingAttachmentQueue()
    @State private var activeUploadTasks: [UUID: Task<Void, Never>] = [:]
    @State private var uploadNotice: String?
    @State private var showingFileImporter: Bool = false
    #if os(iOS)
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #endif
    @State private var galleryPresentation: MumboGalleryPresentation?
    @State private var isDropTargeted: Bool = false

    private static let bottomLockThreshold: CGFloat = 24.0
    private static let bottomAnchorID = "mumbo-chat-bottom-anchor"

    private var maxAttachmentNotice: String {
        "Maximum \(attachmentQueue.maxItems) attachments per message."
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
        onClearDirectMessageTarget: (() -> Void)? = nil,
        onLoadMoreHistory: (() async -> Void)? = nil,
        onSendMessage: @escaping (String) async -> Bool,
        onSendMessageWithAttachments: ((String, [String]) async -> Bool)? = nil,
        onSendDirectMessage: ((DirectMessageTarget, String, [String]) async -> Bool)? = nil,
        onRetryMessage: ((MumboChatMessage) async -> Bool)? = nil,
        onUploadImage: ((Data, String, String, String?) async throws -> MumboAttachment)? = nil,
        onLoadAttachmentData: ((String, MumboAttachmentVariant) async throws -> Data)? = nil,
        onCleanupGalleryPreviews: (() -> Void)? = nil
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
        self.onClearDirectMessageTarget = onClearDirectMessageTarget
        self.onLoadMoreHistory = onLoadMoreHistory
        self.onSendMessage = onSendMessage
        self.onSendMessageWithAttachments = onSendMessageWithAttachments
        self.onSendDirectMessage = onSendDirectMessage
        self.onRetryMessage = onRetryMessage
        self.onUploadImage = onUploadImage
        self.onLoadAttachmentData = onLoadAttachmentData
        self.onCleanupGalleryPreviews = onCleanupGalleryPreviews
    }

    private var visibleMessages: [MumboChatMessage] {
        messages.filter { message in
            if message.kind == .systemEvent || message.senderID == localIdentity {
                return true
            }
            return !(socialPreferences[message.senderID]?.isIgnored ?? false)
        }
    }

    public var body: some View {
        let timeline = MumboMessageGrouper.group(visibleMessages)

        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10, pinnedViews: [.sectionHeaders]) {
                            if hasMoreHistory {
                                loadEarlierHeader
                            }

                            if timeline.isEmpty {
                                emptyStateView
                            } else {
                                ForEach(timeline) { item in
                                    switch item {
                                    case let .systemEvent(event):
                                        systemEventPill(event)
                                            .id(event.id)
                                    case let .group(group):
                                        Section {
                                            VStack(alignment: .leading, spacing: 4) {
                                                ForEach(group.messages) { message in
                                                    messageRow(message)
                                                        .id(message.id)
                                                }
                                            }
                                            .padding(.bottom, 4)
                                        } header: {
                                            stickyGroupHeader(group)
                                        }
                                    }
                                }
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomAnchorID)
                                .background(
                                    GeometryReader { geo in
                                        Color.clear.preference(
                                            key: BottomAnchorOffsetKey.self,
                                            value: geo.frame(in: .named("mumbo-chat-scroll")).maxY
                                        )
                                    }
                                )
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .coordinateSpace(name: "mumbo-chat-scroll")
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { scrollViewportHeight = geo.size.height }
                                .onChange(of: geo.size.height) { _, newHeight in
                                    scrollViewportHeight = newHeight
                                }
                        }
                    )
                    .onPreferenceChange(BottomAnchorOffsetKey.self) { bottomMaxY in
                        guard scrollViewportHeight > 0 else { return }
                        let distanceFromBottom = bottomMaxY - scrollViewportHeight
                        let locked = distanceFromBottom <= Self.bottomLockThreshold
                        if locked != isLockedToBottom {
                            isLockedToBottom = locked
                            if locked {
                                hasUnseenBelow = false
                            }
                        }
                    }
                    .onChange(of: visibleMessages.count) { _, _ in
                        guard let last = visibleMessages.last else { return }
                        let isMine = (last.senderID == localIdentity)
                        if isLockedToBottom || isMine {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            }
                            hasUnseenBelow = false
                        } else {
                            hasUnseenBelow = true
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if hasUnseenBelow && !isLockedToBottom {
                            Button {
                                hasUnseenBelow = false
                                isLockedToBottom = true
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                                }
                            } label: {
                                Label("New messages", systemImage: "arrow.down")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(.regularMaterial, in: Capsule())
                                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 10)
                            .accessibilityLabel("Jump to latest messages")
                        }
                    }
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(Color.accentColor.opacity(0.08))
                        .overlay {
                            Label("Drop image to attach", systemImage: "photo.badge.plus")
                                .font(.headline)
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers)
            }

            Divider()

            composerArea
        }
        #if os(macOS)
        .onPasteCommand(of: [.image, .png, .tiff, .fileURL]) { providers in
            handlePasteProviders(providers)
        }
        #endif
        .onChange(of: channel.id) { _, newChannelID in
            let removedIDs = attachmentQueue.scopeToChannel(newChannelID)
            for id in removedIDs {
                activeUploadTasks[id]?.cancel()
                activeUploadTasks.removeValue(forKey: id)
            }
            uploadNotice = nil
        }
        #if os(iOS)
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            selectedPhotoItems = []
            ingestPhotoPickerItems(newItems)
        }
        #endif
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result {
                enqueueFileURLs(urls)
            }
        }
        .sheet(item: $galleryPresentation) { presentation in
            FullScreenImageGalleryView(
                attachmentIDs: presentation.attachmentIDs,
                initialIndex: presentation.initialIndex,
                metadataByID: attachmentsByID,
                loadData: { id, variant in
                    guard let onLoadAttachmentData else {
                        throw MumboAPIError.invalidResponse
                    }
                    return try await onLoadAttachmentData(id, variant)
                },
                onCleanup: {
                    onCleanupGalleryPreviews?()
                }
            )
        }
    }

    // MARK: - Timeline Components

    private var loadEarlierHeader: some View {
        HStack {
            Spacer()
            Button {
                Task { await onLoadMoreHistory?() }
            } label: {
                if isLoadingHistory {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Load earlier messages", systemImage: "clock.arrow.circlepath")
                        .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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
    }

    private func systemEventPill(_ event: MumboChatMessage) -> some View {
        HStack {
            Spacer()
            HStack(spacing: 5) {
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
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
            Spacer()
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

    private func stickyGroupHeader(_ group: MumboMessageGroup) -> some View {
        let isMine = (group.senderID == localIdentity)
        let isPM = (group.kind == .directMessage)
        let social = isMine ? nil : socialPreferences[group.senderID]
        let isFriend = social?.isFriend ?? false
        let customNote = social?.note
        return HStack(spacing: 8) {
            if isMine && !isPM { Spacer(minLength: 48) }

            HStack(spacing: 6) {
                if isPM {
                    Image(systemName: "envelope.fill")
                        .font(.caption2)
                        .foregroundStyle(.purple)
                    Text(isMine ? "PM to \(group.recipientName ?? group.recipientID ?? "user")" : "PM from \(group.senderName)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.purple)
                } else {
                    avatarInitial(name: group.senderName, isMine: isMine)
                    if isFriend {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.pink)
                            .accessibilityLabel("Friend")
                    }
                    Text(group.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isMine ? Color.accentColor : (isFriend ? Color.pink : .primary))
                }
                if let customNote {
                    HStack(spacing: 3) {
                        Image(systemName: "note.text")
                            .font(.system(size: 8))
                        Text(customNote)
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .accessibilityLabel("Note: \(customNote)")
                }
                Text(group.startedAt, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())

            if !isMine || isPM { Spacer(minLength: 48) }
        }
        .padding(.top, 2)
    }

    private func avatarInitial(name: String, isMine: Bool) -> some View {
        let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
        return Text(initial.isEmpty ? "?" : initial)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(isMine ? Color.accentColor : Color.secondary, in: Circle())
    }

    private func messageRow(_ message: MumboChatMessage) -> some View {
        let isMine = (message.senderID == localIdentity)
        let isPM = (message.kind == .directMessage)
        let isFriend = !isMine && (socialPreferences[message.senderID]?.isFriend ?? false)
        let isFailed = (message.deliveryState == .failed)
        let resolvedBackground: Color = (isFriend && !isPM && !isFailed)
            ? Color.pink.opacity(0.12)
            : bubbleBackground(isMine: isMine, isPM: isPM, isFailed: isFailed)
        let resolvedBorder: Color = (isFriend && !isPM && !isFailed)
            ? Color.pink.opacity(0.28)
            : bubbleBorder(isPM: isPM, isFailed: isFailed)
        let hasBorder = isPM || isFailed || (isFriend && !isPM)
        return HStack(alignment: .bottom, spacing: 6) {
            if isMine && !isPM { Spacer(minLength: 48) }

            VStack(alignment: isMine && !isPM ? .trailing : .leading, spacing: 4) {
                if !message.body.isEmpty {
                    RestrictedMessageBodyView(
                        text: message.body,
                        isMarkdown: message.format == .markdown
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(resolvedBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(resolvedBorder, lineWidth: hasBorder ? 1 : 0)
                    )
                }

                if !message.attachmentIDs.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(Array(message.attachmentIDs.enumerated()), id: \.offset) { index, attID in
                            if let onLoadAttachmentData {
                                ImageAttachmentCardView(
                                    attachmentID: attID,
                                    loadData: onLoadAttachmentData,
                                    onTap: {
                                        galleryPresentation = MumboGalleryPresentation(
                                            attachmentIDs: message.attachmentIDs,
                                            initialIndex: index
                                        )
                                    }
                                )
                            } else {
                                Label("Image attachment", systemImage: "photo")
                                    .font(.caption)
                                    .padding(8)
                                    .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }

                deliveryStatusRow(for: message)
            }

            if !isMine || isPM { Spacer(minLength: 48) }
        }
    }

    private func bubbleBackground(isMine: Bool, isPM: Bool, isFailed: Bool) -> Color {
        if isFailed { return Color.red.opacity(0.12) }
        if isPM { return Color.purple.opacity(0.16) }
        return isMine ? Color.accentColor.opacity(0.20) : Color.systemGray5
    }

    private func bubbleBorder(isPM: Bool, isFailed: Bool) -> Color {
        if isFailed { return Color.red.opacity(0.45) }
        if isPM { return Color.purple.opacity(0.40) }
        return .clear
    }

    @ViewBuilder
    private func deliveryStatusRow(for message: MumboChatMessage) -> some View {
        switch message.deliveryState {
        case .sent:
            EmptyView()
        case .sending:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Sending…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .failed:
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                Text(message.failureReason ?? "Not sent")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                if let onRetryMessage {
                    Button("Retry") {
                        Task { _ = await onRetryMessage(message) }
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    // MARK: - Composer & Image Intake

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let pmTarget = directMessageTarget {
                HStack(spacing: 6) {
                    Image(systemName: "envelope.fill")
                        .font(.caption2)
                        .foregroundStyle(.purple)
                    Text("PM to \(pmTarget.displayName)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.purple)
                    Spacer()
                    Button {
                        onClearDirectMessageTarget?()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel direct message")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.purple.opacity(0.12), in: Capsule())
            }

            if !attachmentQueue.items.isEmpty || uploadNotice != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if !attachmentQueue.items.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(attachmentQueue.items) { item in
                                    pendingAttachmentTile(item)
                                }
                            }
                            .padding(.top, 4)
                            .padding(.trailing, 4)
                        }
                    }

                    if let uploadNotice {
                        Label(uploadNotice, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                if onUploadImage != nil {
                    #if os(iOS)
                    PhotosPicker(
                        selection: $selectedPhotoItems,
                        maxSelectionCount: max(1, attachmentQueue.remainingCapacity),
                        matching: .images,
                        photoLibrary: .shared()
                    ) {
                        Image(systemName: "photo.on.rectangle.angled")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isJoined || isSending || attachmentQueue.isFull)
                    .accessibilityLabel("Choose photos from library")
                    #endif

                    Button {
                        showingFileImporter = true
                    } label: {
                        Image(systemName: "photo.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isJoined || isSending || attachmentQueue.isFull)
                    .help("Attach image")
                    .accessibilityLabel("Attach image")

                    Button {
                        pasteImageFromClipboard()
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isJoined || isSending || attachmentQueue.isFull)
                    .help("Paste image from clipboard")
                    .accessibilityLabel("Paste image from clipboard")
                }

                TextField(
                    composerPlaceholder,
                    text: $draftText,
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .disabled(!isJoined || isSending)
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                        draftText.append("\n")
                        return .handled
                    }
                    submit()
                    return .handled
                }

                Button {
                    submit()
                } label: {
                    Image(systemName: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .accessibilityLabel("Send message")
            }
        }
        .padding(12)
        .background(.ultraThinMaterial)
    }

    private func pendingAttachmentTile(_ item: PendingAttachmentQueueItem) -> some View {
        let isFailed = item.status.isFailed
        let isInFlight = item.status.isInFlight
        return ZStack(alignment: .topTrailing) {
            ZStack {
                if let img = item.preview {
                    Image(platformImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .opacity(isInFlight ? 0.55 : 1.0)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.systemGray5)
                        .frame(width: 56, height: 56)
                        .overlay {
                            if !isInFlight && !isFailed {
                                Image(systemName: "photo")
                                    .foregroundStyle(.secondary)
                            }
                        }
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
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                case .uploading:
                    VStack(spacing: 2) {
                        ProgressView().controlSize(.small)
                        Text("Up…")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(4)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
                        .frame(width: 56, height: 56)
                        .background(Color.red.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Retry upload: \(reason)")
                    .accessibilityLabel("Retry failed attachment upload")
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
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
            .offset(x: 4, y: -4)
            .accessibilityLabel(isInFlight ? "Cancel attachment upload" : "Remove attachment")
        }
    }

    private var composerPlaceholder: String {
        if !isJoined { return "Join channel to send messages…" }
        if let pm = directMessageTarget { return "PM to \(pm.displayName) (Shift+Return for newline)" }
        return "Message #\(channel.name) (Shift+Return for newline)"
    }

    private var canSubmit: Bool {
        attachmentQueue.canSubmit(
            trimmedDraft: draftText.trimmingCharacters(in: .whitespacesAndNewlines),
            isJoined: isJoined,
            isSending: isSending
        )
    }

    private func submit() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSubmit else { return }
        isSending = true
        let submitChannelID = channel.id
        let savedDraft = draftText
        let savedItems = attachmentQueue.takeReadyItems()
        let attachments = savedItems.compactMap { $0.status.uploadedAttachment?.id }
        draftText = ""
        uploadNotice = nil

        Task {
            let sent: Bool
            if let pmTarget = directMessageTarget, let onSendDirectMessage {
                sent = await onSendDirectMessage(pmTarget, text, attachments)
            } else if let onSendMessageWithAttachments {
                sent = await onSendMessageWithAttachments(text, attachments)
            } else {
                sent = await onSendMessage(text)
            }
            if !sent && channel.id == submitChannelID {
                draftText = savedDraft
                attachmentQueue.restoreItems(savedItems)
            }
            isSending = false
        }
    }

    private func enqueueFileURLs(_ urls: [URL]) {
        guard onUploadImage != nil else { return }
        let remaining = attachmentQueue.remainingCapacity
        guard remaining > 0 else {
            uploadNotice = maxAttachmentNotice
            return
        }
        if urls.count > remaining {
            uploadNotice = maxAttachmentNotice
        }
        let targetChannelID = channel.id
        for url in urls.prefix(remaining) {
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
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            let filename = "photo.\(ext)"
            Task { @MainActor in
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
    #endif

    private func enqueueAndUploadImage(data: Data, filename: String) {
        guard onUploadImage != nil else { return }
        guard let item = attachmentQueue.enqueue(
            channelID: channel.id,
            filename: filename,
            sourceData: data
        ) else {
            uploadNotice = maxAttachmentNotice
            return
        }
        if uploadNotice == "No image in clipboard." || uploadNotice == "Could not read image file." {
            uploadNotice = nil
        }
        startUploadTask(for: item, data: data)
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

    private func startUploadTask(for item: PendingAttachmentQueueItem, data: Data) {
        guard let onUploadImage else { return }
        activeUploadTasks[item.localID]?.cancel()
        let localID = item.localID
        let targetChannelID = item.channelID
        let filename = item.filename
        let recipientID = directMessageTarget?.identity

        let task = Task { @MainActor in
            defer { activeUploadTasks.removeValue(forKey: localID) }
            do {
                let compressed = try await MumboImageCompressor.compressOffMainThread(
                    data: data,
                    filename: filename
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
                let uploaded = try await onUploadImage(
                    compressed.data,
                    compressed.mimeType,
                    compressed.filename,
                    recipientID
                )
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

    private func pasteImageFromClipboard() {
        guard onUploadImage != nil else { return }
        guard !attachmentQueue.isFull else {
            uploadNotice = maxAttachmentNotice
            return
        }
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        if let tiff = pb.data(forType: .tiff) {
            enqueueAndUploadImage(data: tiff, filename: "pasted-image.jpg")
            return
        }
        if let png = pb.data(forType: .png) {
            enqueueAndUploadImage(data: png, filename: "pasted-image.png")
            return
        }
        #elseif canImport(UIKit)
        if let image = UIPasteboard.general.image, let jpeg = image.jpegData(compressionQuality: 0.9) {
            enqueueAndUploadImage(data: jpeg, filename: "pasted-image.jpg")
            return
        }
        #endif
        uploadNotice = "No image in clipboard."
    }

    #if os(macOS)
    private func handlePasteProviders(_ providers: [NSItemProvider]) {
        guard onUploadImage != nil, isJoined, !isSending else { return }
        guard !attachmentQueue.isFull else {
            uploadNotice = maxAttachmentNotice
            return
        }
        let targetChannelID = channel.id
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: "pasted-image.png")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.tiff.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.tiff.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: "pasted-image.jpg")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: "pasted-image.jpg")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url,
                          let type = UTType(filenameExtension: url.pathExtension),
                          type.conforms(to: .image) else {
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
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                if acceptedCount >= remaining {
                    uploadNotice = maxAttachmentNotice
                    continue
                }
                acceptedCount += 1
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard channel.id == targetChannelID else { return }
                        enqueueAndUploadImage(data: data, filename: "dropped-image.jpg")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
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
                    guard let url else { return }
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

private struct BottomAnchorOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
