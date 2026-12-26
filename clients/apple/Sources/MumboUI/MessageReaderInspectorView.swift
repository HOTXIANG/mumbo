import MumboCore
import SwiftUI

/// Design tokens for who-read watermark avatar stacks, inline reader summaries,
/// DM receipts, and the interactive Reader Inspector popover/sheet.
/// Recorded as the Apple-First benchmark under `docs/ui-reference/read-receipts-who-read/`.
public enum MumboReadReceiptUIStyle {
    public static let miniAvatarSize: CGFloat = 16
    public static let miniAvatarOverlap: CGFloat = -4
    public static let miniAvatarRingWidth: CGFloat = 1.5
    public static let maxVisibleMiniAvatars: Int = 5
    public static let overflowCapsuleHeight: CGFloat = 16
    public static let overflowCapsuleMinWidth: CGFloat = 20
    public static let overflowCapsuleHorizontalPadding: CGFloat = 4
    public static let inspectorAvatarSize: CGFloat = 28
    public static let popoverWidth: CGFloat = 280
    public static let popoverMaxHeight: CGFloat = 340
    public static let inspectorHorizontalPadding: CGFloat = 14
    public static let inspectorVerticalPadding: CGFloat = 12
    public static let inspectorRowSpacing: CGFloat = 8
    public static let inspectorSectionSpacing: CGFloat = 12
}

/// Pure stack-slice helper bounding visible mini-avatars to `maxVisible` and computing `+N`.
public enum MumboReaderAvatarStackMetrics {
    public struct Slice: Equatable, Sendable {
        public let visible: [MumboMessageReader]
        public let overflowCount: Int
    }

    public static func slice(
        readers: [MumboMessageReader],
        maxVisible: Int = MumboReadReceiptUIStyle.maxVisibleMiniAvatars
    ) -> Slice {
        let cap = max(1, maxVisible)
        if readers.count <= cap {
            return Slice(visible: readers, overflowCount: 0)
        }
        return Slice(
            visible: Array(readers.prefix(cap)),
            overflowCount: readers.count - cap
        )
    }
}

/// Pure, offline-testable data model for the Reader Inspector popover/sheet.
public struct MumboReaderInspectorModel: Equatable, Sendable {
    public struct UnreadParticipant: Identifiable, Equatable, Sendable {
        public var id: String { identity }
        public let identity: String
        public let displayName: String

        public init(identity: String, displayName: String) {
            self.identity = identity
            self.displayName = displayName
        }
    }

    public let readers: [MumboMessageReader]
    public let unreadParticipants: [UnreadParticipant]
    public let isDirectMessage: Bool

    public var isEmpty: Bool {
        readers.isEmpty
    }

    public init(
        readers: [MumboMessageReader],
        unreadParticipants: [UnreadParticipant] = [],
        isDirectMessage: Bool = false
    ) {
        self.readers = readers
        self.unreadParticipants = unreadParticipants
        self.isDirectMessage = isDirectMessage
    }

    public static func build(
        for message: MumboChatMessage,
        channelReadCursors: [MumboReadCursor] = [],
        directPeerReceipt: MumboPeerReadReceipt? = nil,
        directPeerDisplayName: String? = nil,
        channelParticipants: [MumboParticipant] = [],
        presenceParticipants: [PresenceParticipant] = [],
        localIdentity: String? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        historySenderNames: [String: String] = [:]
    ) -> MumboReaderInspectorModel {
        let senderID = message.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        let localID = MumboReadReceiptPolicy.nonEmptyTrimmed(localIdentity)
        let serverMsgID = MumboReadReceiptPolicy.nonEmptyTrimmed(message.serverMessageID) ?? ""

        if message.kind == .directMessage {
            guard !serverMsgID.isEmpty,
                  let receipt = directPeerReceipt,
                  MumboReadReceiptPolicy.isMessageReadByPeer(
                      receipt: receipt,
                      messageID: serverMsgID,
                      messageSeq: message.seq
                  ) else {
                return MumboReaderInspectorModel(readers: [], unreadParticipants: [], isDirectMessage: true)
            }
            let displayName = MumboReadReceiptPolicy.resolveReaderDisplayName(
                identity: receipt.identity,
                cursorDisplayName: receipt.displayName ?? directPeerDisplayName,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames
            )
            let reader = MumboMessageReader(
                identity: receipt.identity,
                displayName: displayName,
                hasAvatar: receipt.hasAvatar,
                avatarETag: receipt.avatarETag,
                readAt: receipt.updatedAt,
                lastReadMessageID: receipt.lastReadMessageID,
                lastReadSeq: receipt.lastReadSeq
            )
            return MumboReaderInspectorModel(
                readers: [reader],
                unreadParticipants: [],
                isDirectMessage: true
            )
        }

        let readers: [MumboMessageReader]
        if serverMsgID.isEmpty {
            readers = []
        } else {
            readers = MumboReadReceiptPolicy.readersForMessage(
                cursors: channelReadCursors,
                messageID: serverMsgID,
                messageSeq: message.seq,
                excludingIdentity: senderID,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames
            )
        }

        let readerIDs = Set(readers.map { $0.identity })
        var seenUnread = Set<String>()
        var unread: [UnreadParticipant] = []
        for participant in channelParticipants {
            guard let pid = MumboReadReceiptPolicy.nonEmptyTrimmed(participant.id) else { continue }
            guard pid != senderID else { continue }
            if senderID == localID && pid == localID { continue }
            guard !readerIDs.contains(pid), seenUnread.insert(pid).inserted else { continue }
            let resolvedName = MumboReadReceiptPolicy.resolveReaderDisplayName(
                identity: pid,
                cursorDisplayName: nil,
                socialPreferences: socialPreferences,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames
            )
            unread.append(UnreadParticipant(identity: pid, displayName: resolvedName))
        }
        unread.sort { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName < rhs.displayName
            }
            return lhs.identity < rhs.identity
        }

        return MumboReaderInspectorModel(
            readers: readers,
            unreadParticipants: unread,
            isDirectMessage: false
        )
    }
}

/// Compact horizontal watermark mini-avatar stack (`16pt`, `-4pt` overlap, `1.5pt` ring, max 5 + `+N`).
public struct MumboReaderAvatarStackView: View {
    public let readers: [MumboMessageReader]
    public let ringColor: Color
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let locale: Locale
    public let loadAvatar: ((String, String?) async throws -> Data?)?

    public init(
        readers: [MumboMessageReader],
        ringColor: Color = .secondarySystemBackground,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        locale: Locale = .current,
        loadAvatar: ((String, String?) async throws -> Data?)? = nil
    ) {
        self.readers = readers
        self.ringColor = ringColor
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.locale = locale
        self.loadAvatar = loadAvatar
    }

    public var body: some View {
        let sliced = MumboReaderAvatarStackMetrics.slice(readers: readers)
        HStack(spacing: MumboReadReceiptUIStyle.miniAvatarOverlap) {
            ForEach(Array(sliced.visible.enumerated()), id: \.element.id) { index, reader in
                let avatarLoader: ((String, String?) async throws -> Data?)? =
                    (reader.hasAvatar == false) ? nil : loadAvatar
                MumboAvatarView(
                    userID: reader.identity,
                    displayName: reader.displayName,
                    size: MumboReadReceiptUIStyle.miniAvatarSize,
                    serverKey: serverKey,
                    identity: localIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    versionKey: avatarVersionsByID[reader.identity] ?? reader.avatarETag,
                    usesInitialFallback: true,
                    loadAvatar: avatarLoader
                )
                .overlay {
                    Circle()
                        .strokeBorder(ringColor, lineWidth: MumboReadReceiptUIStyle.miniAvatarRingWidth)
                }
                .zIndex(Double(sliced.visible.count - index))
                .accessibilityHidden(true)
            }

            if sliced.overflowCount > 0 {
                Text("+\(sliced.overflowCount)")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, MumboReadReceiptUIStyle.overflowCapsuleHorizontalPadding)
                    .frame(
                        minWidth: MumboReadReceiptUIStyle.overflowCapsuleMinWidth,
                        minHeight: MumboReadReceiptUIStyle.overflowCapsuleHeight
                    )
                    .background(Color.primary.opacity(0.12), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(ringColor, lineWidth: MumboReadReceiptUIStyle.miniAvatarRingWidth)
                    }
                    .zIndex(0)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MumboReadReceiptPolicy.formatReaderSummary(readers: readers, locale: locale))
    }
}

/// Interactive Reader Inspector content displayed inside a macOS/iPadOS Popover
/// (`280pt × <=340pt`) or compact iOS Sheet (`.medium`/`.large` detents).
public struct MumboMessageReaderInspectorView: View {
    public let model: MumboReaderInspectorModel
    public let serverKey: String
    public let localIdentity: String
    public let sessionScopeGeneration: UInt64
    public let avatarVersionsByID: [String: String]
    public let loadAvatar: ((String, String?) async throws -> Data?)?
    public let showsHeaderChrome: Bool
    public let onClose: (() -> Void)?

    public init(
        model: MumboReaderInspectorModel,
        serverKey: String = "",
        localIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        avatarVersionsByID: [String: String] = [:],
        loadAvatar: ((String, String?) async throws -> Data?)? = nil,
        showsHeaderChrome: Bool = false,
        onClose: (() -> Void)? = nil
    ) {
        self.model = model
        self.serverKey = serverKey
        self.localIdentity = localIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.avatarVersionsByID = avatarVersionsByID
        self.loadAvatar = loadAvatar
        self.showsHeaderChrome = showsHeaderChrome
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHeaderChrome {
                HStack {
                    Text(String(localized: "Read receipts"))
                        .font(.headline)
                    Spacer()
                    if let onClose {
                        Button {
                            onClose()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Close"))
                    }
                }
                .padding(.horizontal, MumboReadReceiptUIStyle.inspectorHorizontalPadding)
                .padding(.vertical, 10)
                Divider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: MumboReadReceiptUIStyle.inspectorSectionSpacing) {
                    VStack(alignment: .leading, spacing: MumboReadReceiptUIStyle.inspectorRowSpacing) {
                        Text(String(localized: "Read by (\(model.readers.count))"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)

                        if model.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.message")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text(String(localized: "No readers yet"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                        } else {
                            ForEach(model.readers) { reader in
                                readerRow(reader)
                            }
                        }
                    }

                    if !model.isDirectMessage && !model.unreadParticipants.isEmpty {
                        Divider()

                        VStack(alignment: .leading, spacing: MumboReadReceiptUIStyle.inspectorRowSpacing) {
                            Text(String(localized: "Not yet read in channel (\(model.unreadParticipants.count))"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)

                            ForEach(model.unreadParticipants) { member in
                                unreadMemberRow(member)
                            }
                        }
                    }
                }
                .padding(.horizontal, MumboReadReceiptUIStyle.inspectorHorizontalPadding)
                .padding(.vertical, MumboReadReceiptUIStyle.inspectorVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func readerRow(_ reader: MumboMessageReader) -> some View {
        let timeText = MumboReadReceiptPolicy.formatReadTimestamp(reader.readAt)
        let avatarLoader: ((String, String?) async throws -> Data?)? =
            (reader.hasAvatar == false) ? nil : loadAvatar
        return HStack(spacing: 10) {
            MumboAvatarView(
                userID: reader.identity,
                displayName: reader.displayName,
                size: MumboReadReceiptUIStyle.inspectorAvatarSize,
                serverKey: serverKey,
                identity: localIdentity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: avatarVersionsByID[reader.identity] ?? reader.avatarETag,
                usesInitialFallback: true,
                loadAvatar: avatarLoader
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(reader.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("@\(reader.identity)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if let timeText {
                Text(timeText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            timeText.map { "\(reader.displayName), @\(reader.identity), read at \($0)" }
                ?? "\(reader.displayName), @\(reader.identity)"
        )
    }

    private func unreadMemberRow(_ member: MumboReaderInspectorModel.UnreadParticipant) -> some View {
        HStack(spacing: 10) {
            MumboAvatarView(
                userID: member.identity,
                displayName: member.displayName,
                size: MumboReadReceiptUIStyle.inspectorAvatarSize,
                serverKey: serverKey,
                identity: localIdentity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: avatarVersionsByID[member.identity],
                usesInitialFallback: true,
                loadAvatar: loadAvatar
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(member.displayName)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("@\(member.identity)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(member.displayName), @\(member.identity), not yet read")
    }
}
