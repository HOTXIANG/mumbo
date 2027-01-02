import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Transferable payload for dragging a participant between channels.
public struct MumboDraggedParticipant: Codable, Equatable, Hashable, Sendable, Transferable {
    public let participantID: String
    public let sourceChannelID: String

    public init(participantID: String, sourceChannelID: String) {
        self.participantID = participantID
        self.sourceChannelID = sourceChannelID
    }

    public func canDrop(onto targetChannelID: String) -> Bool {
        !participantID.isEmpty && !sourceChannelID.isEmpty && targetChannelID != sourceChannelID
    }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

/// Design tokens for the v3 avatar-only talking indicator in `ChannelTreeView`.
public enum MumboTalkingAvatarStyle {
    public static let usesBarePlaceholder: Bool = true
    public static let rendersFullRowTalkingBackground: Bool = false
    public static let rendersFullRowTalkingBorder: Bool = false
    public static let ringLineWidth: CGFloat = 1.75
    public static let silhouetteGlowOpacity: Double = 0.72
    public static let avatarRingGlowOpacity: Double = 0.68
    public static let glowRadius: CGFloat = 5.0
}

/// Pure, unit-testable resolver for sidebar participant talking indicators.
///
/// In live mode (whenever an `audioTelemetry` store is supplied or `allowStaticPreviewTalkingState`
/// is `false`), `audioTelemetry.isSpeaking(participant.id)` gated by mute/deafen/local-mute flags
/// is the sole source of truth — stale baked `participant.talkingState == .talking` is never OR-ed in.
/// Static `participant.talkingState` is honored only behind an explicit `allowStaticPreviewTalkingState`
/// flag for stateless preview renders that have no `MumboAudioTelemetryStore`.
public enum ChannelTreeTalkingStateResolver {
    public static func canSpeak(_ participant: MumboParticipant) -> Bool {
        !participant.isLocalMuted
            && !participant.isMuted
            && !participant.isDeafened
            && !participant.isServerMuted
            && !participant.isServerDeafened
    }

    public static func isTalking(
        participant: MumboParticipant,
        isTelemetrySpeaking: Bool?,
        allowStaticPreviewTalkingState: Bool = false
    ) -> Bool {
        guard canSpeak(participant) else { return false }
        if let isTelemetrySpeaking {
            return isTelemetrySpeaking
        }
        return allowStaticPreviewTalkingState && participant.talkingState == .talking
    }

    @MainActor
    public static func isTalking(
        participant: MumboParticipant,
        audioTelemetry: MumboAudioTelemetryStore?,
        allowStaticPreviewTalkingState: Bool = false
    ) -> Bool {
        isTalking(
            participant: participant,
            isTelemetrySpeaking: audioTelemetry.map { $0.isSpeaking(participant.id) },
            allowStaticPreviewTalkingState: allowStaticPreviewTalkingState
        )
    }
}

/// Tap outcome emitted by `ChannelRowView` after applying presentation-kind interaction gating.
public enum MumboChannelRowTapAction: Equatable, Sendable {
    case select
    case selectAndJoin
    case toggleCollapse
}

/// Result of resolving a single pointer tap on a channel tree row.
public struct MumboChannelRowTapDecision: Equatable, Sendable {
    public let action: MumboChannelRowTapAction
    public let nextLastTapUptime: TimeInterval

    public init(action: MumboChannelRowTapAction, nextLastTapUptime: TimeInterval) {
        self.action = action
        self.nextLastTapUptime = nextLastTapUptime
    }
}

/// Canonical visual and interaction tokens for sidebar channel rows across all 4 presentation kinds.
public struct MumboChannelRowPresentation: Equatable, Sendable {
    public let kind: MumboChannelPresentationKind
    public let leadingSystemImage: String
    public let leadingIconWeight: Font.Weight
    public let leadingIconSizeDelta: CGFloat
    public let titleFontSizeDelta: CGFloat
    public let titleWeight: Font.Weight
    public let usesSecondaryTitle: Bool
    public let usesGlassRowWhenUnselected: Bool
    public let showsTrailingRestrictedBadge: Bool
    public let showsTrailingPasswordBadge: Bool
    public let showsJoinMenuAction: Bool
    public let restingRowOpacity: Double
    public let topPadding: CGFloat

    public static func resolve(
        for kind: MumboChannelPresentationKind,
        isCollapsed: Bool = false
    ) -> MumboChannelRowPresentation {
        switch kind {
        case .channel:
            return MumboChannelRowPresentation(
                kind: .channel,
                leadingSystemImage: "number",
                leadingIconWeight: .semibold,
                leadingIconSizeDelta: 0,
                titleFontSizeDelta: 0,
                titleWeight: .medium,
                usesSecondaryTitle: false,
                usesGlassRowWhenUnselected: true,
                showsTrailingRestrictedBadge: false,
                showsTrailingPasswordBadge: false,
                showsJoinMenuAction: true,
                restingRowOpacity: 1.0,
                topPadding: 0
            )
        case .passwordChannel:
            return MumboChannelRowPresentation(
                kind: .passwordChannel,
                leadingSystemImage: "number",
                leadingIconWeight: .semibold,
                leadingIconSizeDelta: 0,
                titleFontSizeDelta: 0,
                titleWeight: .medium,
                usesSecondaryTitle: false,
                usesGlassRowWhenUnselected: true,
                showsTrailingRestrictedBadge: false,
                showsTrailingPasswordBadge: true,
                showsJoinMenuAction: true,
                restingRowOpacity: 1.0,
                topPadding: 0
            )
        case .categoryFolder:
            return MumboChannelRowPresentation(
                kind: .categoryFolder,
                leadingSystemImage: isCollapsed ? "folder.fill" : "folder",
                leadingIconWeight: .medium,
                leadingIconSizeDelta: -0.5,
                titleFontSizeDelta: -0.5,
                titleWeight: .semibold,
                usesSecondaryTitle: true,
                usesGlassRowWhenUnselected: false,
                showsTrailingRestrictedBadge: false,
                showsTrailingPasswordBadge: false,
                showsJoinMenuAction: false,
                restingRowOpacity: 1.0,
                topPadding: 2
            )
        case .restrictedChannel:
            return MumboChannelRowPresentation(
                kind: .restrictedChannel,
                leadingSystemImage: "lock.slash",
                leadingIconWeight: .medium,
                leadingIconSizeDelta: -0.5,
                titleFontSizeDelta: 0,
                titleWeight: .regular,
                usesSecondaryTitle: true,
                usesGlassRowWhenUnselected: false,
                showsTrailingRestrictedBadge: false,
                showsTrailingPasswordBadge: false,
                showsJoinMenuAction: false,
                restingRowOpacity: 0.78,
                topPadding: 0
            )
        }
    }

    public static func resolveTap(
        kind: MumboChannelPresentationKind,
        lastTapUptime: TimeInterval,
        now: TimeInterval,
        doubleClickInterval: TimeInterval
    ) -> MumboChannelRowTapDecision {
        switch kind {
        case .categoryFolder:
            return MumboChannelRowTapDecision(action: .toggleCollapse, nextLastTapUptime: 0)
        case .restrictedChannel:
            return MumboChannelRowTapDecision(action: .select, nextLastTapUptime: 0)
        case .channel, .passwordChannel:
            if lastTapUptime > 0 && (now - lastTapUptime) <= doubleClickInterval {
                return MumboChannelRowTapDecision(action: .selectAndJoin, nextLastTapUptime: 0)
            }
            return MumboChannelRowTapDecision(action: .select, nextLastTapUptime: now)
        }
    }
}

private struct ChannelRowSurfaceModifier: ViewModifier {
    let usesGlassRowWhenUnselected: Bool
    let isHighlighted: Bool
    let highlightColor: Color

    func body(content: Content) -> some View {
        if usesGlassRowWhenUnselected || isHighlighted {
            content.modifier(
                TintedGlassRowModifier(
                    isHighlighted: isHighlighted,
                    highlightColor: highlightColor
                )
            )
        } else {
            content
        }
    }
}

private struct ChannelTreeScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Coordinates clearing sidebar search focus and resigning AppKit first responder
/// when clicking non-interactive blank space inside the sidebar.
public enum SidebarFocusCoordinator {
    /// Returns `true` only when a pointer click targets blank non-interactive sidebar space
    /// on a window that currently exists as key window.
    public static func shouldDismissFocus(
        isBlankArea: Bool,
        isInteractiveControl: Bool,
        isSearchField: Bool,
        hasKeyWindow: Bool
    ) -> Bool {
        isBlankArea && !isInteractiveControl && !isSearchField && hasKeyWindow
    }

    /// Clears sidebar search focus and, on macOS, invokes `NSApp.keyWindow?.makeFirstResponder(nil)`
    /// when all blank-area guard conditions pass.
    @discardableResult
    @MainActor
    public static func dismissFocus(
        isBlankArea: Bool = true,
        isInteractiveControl: Bool = false,
        isSearchField: Bool = false,
        hasKeyWindow: Bool? = nil,
        clearSearchFocus: (() -> Void)? = nil,
        resignFirstResponder: (() -> Bool)? = nil
    ) -> Bool {
        if isBlankArea && !isInteractiveControl && !isSearchField {
            clearSearchFocus?()
        }

        #if os(macOS)
        let resolvedHasKeyWindow = hasKeyWindow ?? (NSApp?.keyWindow != nil)
        guard shouldDismissFocus(
            isBlankArea: isBlankArea,
            isInteractiveControl: isInteractiveControl,
            isSearchField: isSearchField,
            hasKeyWindow: resolvedHasKeyWindow
        ) else {
            return false
        }
        if let resignFirstResponder {
            return resignFirstResponder()
        }
        guard let keyWindow = NSApp?.keyWindow else {
            return false
        }
        return keyWindow.makeFirstResponder(nil)
        #else
        _ = hasKeyWindow
        _ = resignFirstResponder
        return false
        #endif
    }
}

/// Hierarchical channel tree ported from NeoMumble's `ChannelRowView` / `UserRowView` / `TalkingAvatarView`.
public struct ChannelTreeView: View {
    /// `ChannelTreeView` no longer emits a top-of-scroll RTT row; the canonical sidebar
    /// latency indicator lives in `MumboWorkspaceView.sidebarFooter`.
    public static let rendersHeaderLatencyRow: Bool = false

    public let nodes: [MumboChannelNode]
    public let pinnedChannels: [MumboChannel]
    public let pinnedChannelIDs: Set<String>
    public let hiddenChannelIDs: Set<String>
    public let activeChannelID: String?
    public let selectedChannelID: String?
    public let switchTransition: ChannelSwitchTransition
    public let channelSwitchStore: MumboChannelSwitchStore?
    public let rootChannelID: String
    public let participantsByChannel: [String: [MumboParticipant]]
    public let onSelectChannel: (MumboChannel) -> Void
    public let onJoinChannel: ((MumboChannel) -> Void)?
    public let onCreateSubchannel: ((MumboChannel) -> Void)?
    public let onCopyChannelLink: ((MumboChannel) -> Void)?
    public let onEditChannel: ((MumboChannel) -> Void)?
    public let onOpenACL: ((MumboChannel) -> Void)?
    public let onOpenE2EE: ((MumboChannel) -> Void)?
    public let canManageACL: Bool
    public let onShowChannelInfo: ((MumboChannel) -> Void)?
    public let onTogglePinChannel: ((MumboChannel) -> Void)?
    public let onToggleHideChannel: ((MumboChannel) -> Void)?
    public let onDeleteChannel: ((MumboChannel) -> Void)?
    public let canDeleteChannel: ((MumboChannel) -> Bool)?
    public let onSetParticipantVolume: ((String, Double) -> Void)?
    public let onSetParticipantLocalMuted: ((String, Bool) -> Void)?
    public let onResetParticipantAudio: ((String) -> Void)?
    public let onOpenAudioMixer: ((MumboParticipant) -> Void)?
    public let canModerate: Bool
    public let canMoveParticipant: ((MumboParticipant, String, String?) -> Bool)?
    public let movingParticipant: MumboParticipant?
    public let onBeginMoveParticipant: ((MumboParticipant) -> Void)?
    public let onPresentMovePicker: ((MumboParticipant) -> Void)?
    public let onCancelMoveParticipant: (() -> Void)?
    public let onMoveParticipantToChannel: ((MumboParticipant, MumboChannel) -> Void)?
    public let onPullOffsetChanged: ((CGFloat) -> Void)?
    public let onToggleServerMute: ((MumboParticipant) -> Void)?
    public let onToggleServerDeafen: ((MumboParticipant) -> Void)?
    public let onTogglePrioritySpeaker: ((MumboParticipant) -> Void)?
    public let onKickParticipant: ((MumboParticipant) -> Void)?
    public let onBanParticipant: ((MumboParticipant) -> Void)?
    public let onResetParticipantBio: ((MumboParticipant) -> Void)?
    public let socialPreferences: [String: ParticipantSocialPreference]
    public let onSetParticipantFriend: ((String, Bool) -> Void)?
    public let onSetParticipantIgnored: ((String, Bool) -> Void)?
    public let onSetParticipantNote: ((String, String?) -> Void)?
    public let unreadCountsByChannel: [String: Int]
    public let unreadMentionCountsByChannel: [String: Int]
    public let directConversations: [MumboDirectConversation]
    public let onlineParticipantIDs: Set<String>
    public let directMessageCandidates: [MumboDirectMessageCandidate]
    public let selectedDirectPeerIdentity: String?
    public let onSelectDirectConversation: ((MumboDirectConversation) -> Void)?
    public let onStartNewDirectMessage: ((MumboDirectMessageCandidate) -> Void)?
    public let onExpandDirectMessagesSection: (() -> Void)?
    public let liveStreamCountByChannel: [String: Int]
    public let onGoLive: ((MumboChannel) -> Void)?
    public let onWatchLive: ((MumboChannel) -> Void)?
    public let onSendDirectMessage: ((MumboParticipant) -> Void)?
    public let onToggleIgnoreParticipant: ((MumboParticipant) -> Void)?
    public let isParticipantIgnored: ((String) -> Bool)?
    public let isPriorityDuckingEnabled: Bool
    /// Retained for source compatibility only; ignored for rendering because the canonical
    /// sidebar RTT readout lives in `MumboWorkspaceView.sidebarFooter`.
    public let serverLatencyMs: Int?
    /// Retained for source compatibility only; ignored for rendering because the canonical
    /// sidebar RTT readout lives in `MumboWorkspaceView.sidebarFooter`.
    public let serverLatencyTier: MumboLatencyTier
    public let audioTelemetry: MumboAudioTelemetryStore?
    public let avatarServerKey: String
    public let avatarIdentity: String
    public let sessionScopeGeneration: UInt64
    public let userProfilesByID: [String: MumboUserProfile]
    public let avatarVersionsByID: [String: String]
    public let onLoadUserProfile: ((String) async throws -> MumboUserProfile)?
    public let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    public let onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)?
    public let onBlankAreaTap: (() -> Void)?
    public let audioMixContext: MumboChannelTreeAudioMixContext?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedChannelIDs: Set<String> = []
    @State private var isDirectMessagesExpanded: Bool = true
    @State private var activeUserPopover: UserPopoverTarget?
    @StateObject private var scrollEdgeTracker = ChannelScrollEdgeTracker()

    public init(
        nodes: [MumboChannelNode],
        pinnedChannels: [MumboChannel] = [],
        pinnedChannelIDs: Set<String> = [],
        hiddenChannelIDs: Set<String> = [],
        activeChannelID: String? = nil,
        selectedChannelID: String? = nil,
        switchTransition: ChannelSwitchTransition = .idle,
        channelSwitchStore: MumboChannelSwitchStore? = nil,
        rootChannelID: String = "root",
        participantsByChannel: [String: [MumboParticipant]] = [:],
        onSelectChannel: @escaping (MumboChannel) -> Void,
        onJoinChannel: ((MumboChannel) -> Void)? = nil,
        onCreateSubchannel: ((MumboChannel) -> Void)? = nil,
        onCopyChannelLink: ((MumboChannel) -> Void)? = nil,
        onEditChannel: ((MumboChannel) -> Void)? = nil,
        onOpenACL: ((MumboChannel) -> Void)? = nil,
        onOpenE2EE: ((MumboChannel) -> Void)? = nil,
        canManageACL: Bool = false,
        onShowChannelInfo: ((MumboChannel) -> Void)? = nil,
        onTogglePinChannel: ((MumboChannel) -> Void)? = nil,
        onToggleHideChannel: ((MumboChannel) -> Void)? = nil,
        onDeleteChannel: ((MumboChannel) -> Void)? = nil,
        canDeleteChannel: ((MumboChannel) -> Bool)? = nil,
        onSetParticipantVolume: ((String, Double) -> Void)? = nil,
        onSetParticipantLocalMuted: ((String, Bool) -> Void)? = nil,
        onResetParticipantAudio: ((String) -> Void)? = nil,
        onOpenAudioMixer: ((MumboParticipant) -> Void)? = nil,
        canModerate: Bool = false,
        canMoveParticipant: ((MumboParticipant, String, String?) -> Bool)? = nil,
        movingParticipant: MumboParticipant? = nil,
        onBeginMoveParticipant: ((MumboParticipant) -> Void)? = nil,
        onPresentMovePicker: ((MumboParticipant) -> Void)? = nil,
        onCancelMoveParticipant: (() -> Void)? = nil,
        onMoveParticipantToChannel: ((MumboParticipant, MumboChannel) -> Void)? = nil,
        onPullOffsetChanged: ((CGFloat) -> Void)? = nil,
        onToggleServerMute: ((MumboParticipant) -> Void)? = nil,
        onToggleServerDeafen: ((MumboParticipant) -> Void)? = nil,
        onTogglePrioritySpeaker: ((MumboParticipant) -> Void)? = nil,
        onKickParticipant: ((MumboParticipant) -> Void)? = nil,
        onBanParticipant: ((MumboParticipant) -> Void)? = nil,
        onResetParticipantBio: ((MumboParticipant) -> Void)? = nil,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        onSetParticipantFriend: ((String, Bool) -> Void)? = nil,
        onSetParticipantIgnored: ((String, Bool) -> Void)? = nil,
        onSetParticipantNote: ((String, String?) -> Void)? = nil,
        unreadCountsByChannel: [String: Int] = [:],
        unreadMentionCountsByChannel: [String: Int] = [:],
        directConversations: [MumboDirectConversation] = [],
        onlineParticipantIDs: Set<String> = [],
        directMessageCandidates: [MumboDirectMessageCandidate] = [],
        selectedDirectPeerIdentity: String? = nil,
        onSelectDirectConversation: ((MumboDirectConversation) -> Void)? = nil,
        onStartNewDirectMessage: ((MumboDirectMessageCandidate) -> Void)? = nil,
        onExpandDirectMessagesSection: (() -> Void)? = nil,
        liveStreamCountByChannel: [String: Int] = [:],
        onGoLive: ((MumboChannel) -> Void)? = nil,
        onWatchLive: ((MumboChannel) -> Void)? = nil,
        onSendDirectMessage: ((MumboParticipant) -> Void)? = nil,
        onToggleIgnoreParticipant: ((MumboParticipant) -> Void)? = nil,
        isParticipantIgnored: ((String) -> Bool)? = nil,
        isPriorityDuckingEnabled: Bool = true,
        serverLatencyMs: Int? = nil,
        serverLatencyTier: MumboLatencyTier = .unreachable,
        audioTelemetry: MumboAudioTelemetryStore? = nil,
        avatarServerKey: String = "",
        avatarIdentity: String = "",
        sessionScopeGeneration: UInt64 = 0,
        userProfilesByID: [String: MumboUserProfile] = [:],
        avatarVersionsByID: [String: String] = [:],
        onLoadUserProfile: ((String) async throws -> MumboUserProfile)? = nil,
        onLoadUserAvatar: ((String, String?) async throws -> Data?)? = nil,
        onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)? = nil,
        onBlankAreaTap: (() -> Void)? = nil,
        audioMixContext: MumboChannelTreeAudioMixContext? = nil
    ) {
        self.nodes = nodes
        self.pinnedChannels = pinnedChannels
        self.pinnedChannelIDs = pinnedChannelIDs
        self.hiddenChannelIDs = hiddenChannelIDs
        self.activeChannelID = activeChannelID
        self.selectedChannelID = selectedChannelID
        self.switchTransition = switchTransition
        self.channelSwitchStore = channelSwitchStore
        self.rootChannelID = rootChannelID
        self.participantsByChannel = participantsByChannel
        self.onSelectChannel = onSelectChannel
        self.onJoinChannel = onJoinChannel
        self.onCreateSubchannel = onCreateSubchannel
        self.onCopyChannelLink = onCopyChannelLink
        self.onEditChannel = onEditChannel
        self.onOpenACL = onOpenACL
        self.onOpenE2EE = onOpenE2EE
        self.canManageACL = canManageACL
        self.onShowChannelInfo = onShowChannelInfo
        self.onTogglePinChannel = onTogglePinChannel
        self.onToggleHideChannel = onToggleHideChannel
        self.onDeleteChannel = onDeleteChannel
        self.canDeleteChannel = canDeleteChannel
        self.onSetParticipantVolume = onSetParticipantVolume
        self.onSetParticipantLocalMuted = onSetParticipantLocalMuted
        self.onResetParticipantAudio = onResetParticipantAudio
        self.onOpenAudioMixer = onOpenAudioMixer
        self.canModerate = canModerate
        self.canMoveParticipant = canMoveParticipant
        self.movingParticipant = movingParticipant
        self.onBeginMoveParticipant = onBeginMoveParticipant
        self.onPresentMovePicker = onPresentMovePicker
        self.onCancelMoveParticipant = onCancelMoveParticipant
        self.onMoveParticipantToChannel = onMoveParticipantToChannel
        self.onPullOffsetChanged = onPullOffsetChanged
        self.onToggleServerMute = onToggleServerMute
        self.onToggleServerDeafen = onToggleServerDeafen
        self.onTogglePrioritySpeaker = onTogglePrioritySpeaker
        self.onKickParticipant = onKickParticipant
        self.onBanParticipant = onBanParticipant
        self.onResetParticipantBio = onResetParticipantBio
        self.socialPreferences = socialPreferences
        self.onSetParticipantFriend = onSetParticipantFriend
        self.onSetParticipantIgnored = onSetParticipantIgnored
        self.onSetParticipantNote = onSetParticipantNote
        self.unreadCountsByChannel = unreadCountsByChannel
        self.unreadMentionCountsByChannel = unreadMentionCountsByChannel
        self.directConversations = directConversations
        self.onlineParticipantIDs = onlineParticipantIDs
        self.directMessageCandidates = directMessageCandidates
        self.selectedDirectPeerIdentity = selectedDirectPeerIdentity
        self.onSelectDirectConversation = onSelectDirectConversation
        self.onStartNewDirectMessage = onStartNewDirectMessage
        self.onExpandDirectMessagesSection = onExpandDirectMessagesSection
        self.liveStreamCountByChannel = liveStreamCountByChannel
        self.onGoLive = onGoLive
        self.onWatchLive = onWatchLive
        self.onSendDirectMessage = onSendDirectMessage
        self.onToggleIgnoreParticipant = onToggleIgnoreParticipant
        self.isParticipantIgnored = isParticipantIgnored
        self.isPriorityDuckingEnabled = isPriorityDuckingEnabled
        self.serverLatencyMs = serverLatencyMs
        self.serverLatencyTier = serverLatencyTier
        self.audioTelemetry = audioTelemetry
        self.avatarServerKey = avatarServerKey
        self.avatarIdentity = avatarIdentity
        self.sessionScopeGeneration = sessionScopeGeneration
        self.userProfilesByID = userProfilesByID
        self.avatarVersionsByID = avatarVersionsByID
        self.onLoadUserProfile = onLoadUserProfile
        self.onLoadUserAvatar = onLoadUserAvatar
        self.onResetUserBio = onResetUserBio
        self.onBlankAreaTap = onBlankAreaTap
        self.audioMixContext = audioMixContext
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            #if os(macOS)
            ScrollView(.vertical, showsIndicators: false) {
                channelTreeStack
                    .background(alignment: .top) {
                        scrollOffsetProbe
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background {
                        MacChannelScrollBarSuppressor()
                    }
            }
            .scrollIndicators(.hidden)
            .coordinateSpace(name: Self.scrollCoordinateSpaceName)
            .scrollBounceBehavior(.always, axes: .vertical)
            .modifier(
                ChannelPullOffsetObserverModifier(
                    onPullOffsetChanged: { offset in
                        scrollEdgeTracker.isAtTop = offset >= -2
                        onPullOffsetChanged?(offset)
                    }
                )
            )
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleBlankAreaTap()
                    }
            }
            .background {
                ChannelSidebarScrollPullOverlay(
                    isAtTop: { scrollEdgeTracker.isAtTop },
                    onPullOffsetChanged: { offset in
                        onPullOffsetChanged?(offset)
                    }
                )
            }
            .mumboScrollEdgeEffect(
                edges: [.top, .bottom],
                style: .soft,
                hasContent: !nodes.isEmpty || !pinnedChannels.isEmpty
            )
            #else
            ScrollView(.vertical, showsIndicators: false) {
                channelTreeStack
                    .background(alignment: .top) {
                        scrollOffsetProbe
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollIndicators(.hidden)
            .coordinateSpace(name: Self.scrollCoordinateSpaceName)
            .scrollBounceBehavior(.always, axes: .vertical)
            .modifier(
                ChannelPullOffsetObserverModifier(
                    onPullOffsetChanged: { offset in
                        scrollEdgeTracker.isAtTop = offset >= -2
                        onPullOffsetChanged?(offset)
                    }
                )
            )
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleBlankAreaTap()
                    }
            }
            .mumboScrollEdgeEffect(
                edges: [.top, .bottom],
                style: .soft,
                hasContent: !nodes.isEmpty || !pinnedChannels.isEmpty
            )
            #endif

            if let movingParticipant {
                MoveParticipantTargetBar(
                    participant: movingParticipant,
                    onCancel: {
                        InteractionFeedback.cancel()
                        onCancelMoveParticipant?()
                    }
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
            }
        }
        .animation(MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: movingParticipant?.id)
    }

    private static let scrollCoordinateSpaceName = "mumbo-channel-tree-scroll"

    private var scrollOffsetProbe: some View {
        GeometryReader { proxy in
            Color.clear
                .preference(
                    key: ChannelTreeScrollOffsetPreferenceKey.self,
                    value: proxy.frame(in: .named(Self.scrollCoordinateSpaceName)).minY
                )
        }
        .frame(height: 0)
        .allowsHitTesting(false)
    }

    private func resolveDraggedParticipant(_ payload: MumboDraggedParticipant, onto targetChannel: MumboChannel) -> Bool {
        guard payload.canDrop(onto: targetChannel.id),
              let onMoveParticipantToChannel else {
            return false
        }
        let participant = participantsByChannel[payload.sourceChannelID]?.first(where: { $0.id == payload.participantID })
            ?? participantsByChannel.values.lazy.flatMap({ $0 }).first(where: { $0.id == payload.participantID })
        guard let participant else { return false }
        let allowed = canMoveParticipant?(participant, payload.sourceChannelID, targetChannel.id)
            ?? (participant.isSelf || canModerate)
        guard allowed else { return false }
        onMoveParticipantToChannel(participant, targetChannel)
        return true
    }

    private func handleBlankAreaTap() {
        if let onBlankAreaTap {
            onBlankAreaTap()
        } else {
            SidebarFocusCoordinator.dismissFocus()
        }
    }

    private var channelTreeStack: some View {
        LazyVStack(alignment: .leading, spacing: MumboChannelMetrics.rowSpacing) {
            if onSelectDirectConversation != nil || onStartNewDirectMessage != nil || !directConversations.isEmpty {
                MumboDirectMessageSectionView(
                    conversations: directConversations,
                    onlineParticipantIDs: onlineParticipantIDs,
                    candidateParticipants: directMessageCandidates,
                    selectedPeerIdentity: selectedDirectPeerIdentity,
                    localIdentity: avatarIdentity,
                    socialPreferences: socialPreferences,
                    serverKey: avatarServerKey,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionsByID: avatarVersionsByID,
                    isExpanded: $isDirectMessagesExpanded,
                    onLoadUserAvatar: onLoadUserAvatar,
                    onSelectConversation: { conversation in
                        onSelectDirectConversation?(conversation)
                    },
                    onStartNewDirectMessage: { candidate in
                        onStartNewDirectMessage?(candidate)
                    },
                    onExpandSection: onExpandDirectMessagesSection
                )
                Divider()
                    .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
                    .padding(.vertical, 4)
            }

            if !pinnedChannels.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("PINNED")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
                        .padding(.top, 2)

                        ForEach(pinnedChannels) { channel in
                            let node = MumboChannelNode(channel: channel)
                            let participants = participantsByChannel[channel.id] ?? []
                            let deletable = canDeleteChannel?(channel) ?? (
                                channel.id != rootChannelID && participants.isEmpty
                            )
                            let isMoveTarget = movingParticipant != nil && movingParticipant?.channelID != channel.id
                            ChannelRowView(
                                node: node,
                                depth: 0,
                                isActive: channel.id == activeChannelID,
                                isSelected: channel.id == selectedChannelID,
                                isMoveTarget: isMoveTarget,
                                isSwitchingTarget: channelSwitchStore == nil ? switchTransition.isTargeting(channelID: channel.id) : false,
                                switchProgress: channelSwitchStore == nil ? (switchTransition.isTargeting(channelID: channel.id) ? switchTransition.progress : 0.0) : 0.0,
                                channelSwitchStore: channelSwitchStore,
                                isCollapsed: false,
                                isPinned: true,
                                isHidden: hiddenChannelIDs.contains(channel.id),
                                isRoot: channel.id == rootChannelID,
                                participants: participants,
                                deletable: deletable,
                                activeUserPopover: $activeUserPopover,
                                onToggleCollapse: {},
                                onSelect: {
                                    if let moving = movingParticipant, moving.channelID != channel.id {
                                        onMoveParticipantToChannel?(moving, channel)
                                    } else {
                                        onSelectChannel(channel)
                                    }
                                },
                                onJoin: { (onJoinChannel ?? onSelectChannel)(channel) },
                                onCreateSubchannel: onCreateSubchannel.map { handler in { handler(channel) } },
                                onCopyChannelLink: onCopyChannelLink.map { handler in { handler(channel) } },
                                onEdit: onEditChannel.map { handler in { handler(channel) } },
                                onOpenACL: onOpenACL.map { handler in { handler(channel) } },
                                onOpenE2EE: onOpenE2EE.map { handler in { handler(channel) } },
                                canManageACL: canManageACL,
                                onShowInfo: onShowChannelInfo.map { handler in { handler(channel) } },
                                onTogglePin: onTogglePinChannel.map { handler in { handler(channel) } },
                                onToggleHide: onToggleHideChannel.map { handler in { handler(channel) } },
                                onDelete: onDeleteChannel.map { handler in { handler(channel) } },
                                onSetParticipantVolume: onSetParticipantVolume,
                                onSetParticipantLocalMuted: onSetParticipantLocalMuted,
                                onResetParticipantAudio: onResetParticipantAudio,
                                onOpenAudioMixer: onOpenAudioMixer,
                                canModerate: canModerate,
                                canMoveParticipant: canMoveParticipant,
                                onBeginMoveParticipant: onBeginMoveParticipant,
                                onPresentMovePicker: onPresentMovePicker,
                                onDropParticipant: { payload in
                                    resolveDraggedParticipant(payload, onto: channel)
                                },
                                isDragEnabled: onMoveParticipantToChannel != nil,
                                onToggleServerMute: onToggleServerMute,
                                onToggleServerDeafen: onToggleServerDeafen,
                                onTogglePrioritySpeaker: onTogglePrioritySpeaker,
                                onKickParticipant: onKickParticipant,
                                onBanParticipant: onBanParticipant,
                                onResetParticipantBio: onResetParticipantBio,
                                socialPreferences: socialPreferences,
                                onSetParticipantFriend: onSetParticipantFriend,
                                onSetParticipantIgnored: onSetParticipantIgnored,
                                onSetParticipantNote: onSetParticipantNote,
                                unreadCount: unreadCountsByChannel[channel.id] ?? 0,
                                unreadMentionCount: unreadMentionCountsByChannel[channel.id] ?? 0,
                                liveStreamCount: liveStreamCountByChannel[channel.id] ?? 0,
                                onGoLive: onGoLive.map { handler in { handler(channel) } },
                                onWatchLive: onWatchLive.map { handler in { handler(channel) } },
                                onSendDirectMessage: onSendDirectMessage,
                                onToggleIgnoreParticipant: onToggleIgnoreParticipant,
                                isParticipantIgnored: isParticipantIgnored,
                                isPriorityDuckingEnabled: isPriorityDuckingEnabled,
                                audioTelemetry: audioTelemetry,
                                avatarServerKey: avatarServerKey,
                                avatarIdentity: avatarIdentity,
                                sessionScopeGeneration: sessionScopeGeneration,
                                userProfilesByID: userProfilesByID,
                                avatarVersionsByID: avatarVersionsByID,
                                onLoadUserProfile: onLoadUserProfile,
                                onLoadUserAvatar: onLoadUserAvatar,
                                onResetUserBio: onResetUserBio,
                                audioMixContext: audioMixContext
                            )
                        }

                        if !nodes.isEmpty {
                            Divider()
                                .padding(.vertical, 4)
                        }
                    }

                    ForEach(visibleNodes(from: nodes, depth: 0), id: \.node.id) { entry in
                        let channel = entry.node.channel
                        let participants = participantsByChannel[entry.node.id] ?? []
                        let deletable = canDeleteChannel?(channel) ?? (
                            channel.id != rootChannelID
                                && entry.node.children.isEmpty
                                && participants.isEmpty
                        )
                        let isMoveTarget = movingParticipant != nil && movingParticipant?.channelID != channel.id

                        ChannelRowView(
                            node: entry.node,
                            depth: entry.depth,
                            isActive: entry.node.id == activeChannelID,
                            isSelected: entry.node.id == selectedChannelID,
                            isMoveTarget: isMoveTarget,
                            isSwitchingTarget: channelSwitchStore == nil ? switchTransition.isTargeting(channelID: entry.node.id) : false,
                            switchProgress: channelSwitchStore == nil ? (switchTransition.isTargeting(channelID: entry.node.id) ? switchTransition.progress : 0.0) : 0.0,
                            channelSwitchStore: channelSwitchStore,
                            isCollapsed: collapsedChannelIDs.contains(entry.node.id),
                            isPinned: pinnedChannelIDs.contains(entry.node.id),
                            isHidden: hiddenChannelIDs.contains(entry.node.id),
                            isRoot: entry.node.id == rootChannelID,
                            participants: participants,
                            deletable: deletable,
                            activeUserPopover: $activeUserPopover,
                            onToggleCollapse: {
                                withAnimation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion)) {
                                    toggleCollapse(entry.node.id)
                                }
                            },
                            onSelect: {
                                if let moving = movingParticipant, moving.channelID != channel.id {
                                    onMoveParticipantToChannel?(moving, channel)
                                } else {
                                    onSelectChannel(channel)
                                }
                            },
                            onJoin: {
                                (onJoinChannel ?? onSelectChannel)(channel)
                            },
                            onCreateSubchannel: onCreateSubchannel.map { handler in
                                { handler(channel) }
                            },
                            onCopyChannelLink: onCopyChannelLink.map { handler in
                                { handler(channel) }
                            },
                            onEdit: onEditChannel.map { handler in
                                { handler(channel) }
                            },
                            onOpenACL: onOpenACL.map { handler in
                                { handler(channel) }
                            },
                            onOpenE2EE: onOpenE2EE.map { handler in
                                { handler(channel) }
                            },
                            canManageACL: canManageACL,
                            onShowInfo: onShowChannelInfo.map { handler in
                                { handler(channel) }
                            },
                            onTogglePin: onTogglePinChannel.map { handler in
                                { handler(channel) }
                            },
                            onToggleHide: onToggleHideChannel.map { handler in
                                { handler(channel) }
                            },
                            onDelete: onDeleteChannel.map { handler in
                                { handler(channel) }
                            },
                            onSetParticipantVolume: onSetParticipantVolume,
                            onSetParticipantLocalMuted: onSetParticipantLocalMuted,
                            onResetParticipantAudio: onResetParticipantAudio,
                            onOpenAudioMixer: onOpenAudioMixer,
                            canModerate: canModerate,
                            canMoveParticipant: canMoveParticipant,
                            onBeginMoveParticipant: onBeginMoveParticipant,
                            onPresentMovePicker: onPresentMovePicker,
                            onDropParticipant: { payload in
                                resolveDraggedParticipant(payload, onto: channel)
                            },
                            isDragEnabled: onMoveParticipantToChannel != nil,
                            onToggleServerMute: onToggleServerMute,
                            onToggleServerDeafen: onToggleServerDeafen,
                            onTogglePrioritySpeaker: onTogglePrioritySpeaker,
                            onKickParticipant: onKickParticipant,
                            onBanParticipant: onBanParticipant,
                            onResetParticipantBio: onResetParticipantBio,
                            socialPreferences: socialPreferences,
                            onSetParticipantFriend: onSetParticipantFriend,
                            onSetParticipantIgnored: onSetParticipantIgnored,
                            onSetParticipantNote: onSetParticipantNote,
                            unreadCount: unreadCountsByChannel[entry.node.id] ?? 0,
                            unreadMentionCount: unreadMentionCountsByChannel[entry.node.id] ?? 0,
                            liveStreamCount: liveStreamCountByChannel[entry.node.id] ?? 0,
                            onGoLive: onGoLive.map { handler in { handler(channel) } },
                            onWatchLive: onWatchLive.map { handler in { handler(channel) } },
                            onSendDirectMessage: onSendDirectMessage,
                            onToggleIgnoreParticipant: onToggleIgnoreParticipant,
                            isParticipantIgnored: isParticipantIgnored,
                            isPriorityDuckingEnabled: isPriorityDuckingEnabled,
                            audioTelemetry: audioTelemetry,
                            avatarServerKey: avatarServerKey,
                            avatarIdentity: avatarIdentity,
                            sessionScopeGeneration: sessionScopeGeneration,
                            userProfilesByID: userProfilesByID,
                            avatarVersionsByID: avatarVersionsByID,
                            onLoadUserProfile: onLoadUserProfile,
                            onLoadUserAvatar: onLoadUserAvatar,
                            onResetUserBio: onResetUserBio,
                            audioMixContext: audioMixContext
                        )
                        .transition(
                            entry.depth > 0
                                ? MumboMotionTokens.disclosureTransition(reduceMotion: reduceMotion)
                                : .identity
                        )
                    }
                }
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: collapsedChannelIDs
                )
                .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
                .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
                .padding(.bottom, movingParticipant == nil ? 0 : 64)
    }

    public static func latencyTierColor(_ tier: MumboLatencyTier) -> Color {
        switch tier {
        case .good: return .green
        case .fair: return .yellow
        case .poor: return .orange
        case .unreachable: return .red
        }
    }

    private func toggleCollapse(_ id: String) {
        if collapsedChannelIDs.contains(id) {
            collapsedChannelIDs.remove(id)
        } else {
            collapsedChannelIDs.insert(id)
        }
    }

    private func visibleNodes(
        from list: [MumboChannelNode],
        depth: Int
    ) -> [(node: MumboChannelNode, depth: Int)] {
        var result: [(node: MumboChannelNode, depth: Int)] = []
        for node in list {
            result.append((node, depth))
            if !collapsedChannelIDs.contains(node.id) {
                result.append(contentsOf: visibleNodes(from: node.children, depth: depth + 1))
            }
        }
        return result
    }
}

private struct MoveParticipantTargetBar: View {
    let participant: MumboParticipant
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.right.arrow.left.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("Move \(participant.displayName)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("Tap a destination channel")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button("Cancel", action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Cancel moving \(participant.displayName)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .modifier(GlassEffectModifier(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Move \(participant.displayName). Tap a destination channel or cancel.")
    }
}

private enum UserRowPopoverKind: String, Identifiable, Equatable {
    case audio
    case note
    case profile

    var id: String { rawValue }
}

private struct UserPopoverTarget: Identifiable, Equatable {
    let participantID: String
    let kind: UserRowPopoverKind

    var id: String { "\(participantID)-\(kind.rawValue)" }
}

private struct ChannelRowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let node: MumboChannelNode
    let depth: Int
    let isActive: Bool
    let isSelected: Bool
    let isMoveTarget: Bool
    let isSwitchingTarget: Bool
    let switchProgress: Double
    let channelSwitchStore: MumboChannelSwitchStore?
    let isCollapsed: Bool
    let isPinned: Bool
    let isHidden: Bool
    let isRoot: Bool
    let participants: [MumboParticipant]
    let deletable: Bool
    @Binding var activeUserPopover: UserPopoverTarget?
    let onToggleCollapse: () -> Void
    let onSelect: () -> Void
    let onJoin: () -> Void
    let onCreateSubchannel: (() -> Void)?
    let onCopyChannelLink: (() -> Void)?
    let onEdit: (() -> Void)?
    let onOpenACL: (() -> Void)?
    let onOpenE2EE: (() -> Void)?
    let canManageACL: Bool
    let onShowInfo: (() -> Void)?
    let onTogglePin: (() -> Void)?
    let onToggleHide: (() -> Void)?
    let onDelete: (() -> Void)?
    let onSetParticipantVolume: ((String, Double) -> Void)?
    let onSetParticipantLocalMuted: ((String, Bool) -> Void)?
    let onResetParticipantAudio: ((String) -> Void)?
    let onOpenAudioMixer: ((MumboParticipant) -> Void)?
    let canModerate: Bool
    let canMoveParticipant: ((MumboParticipant, String, String?) -> Bool)?
    let onBeginMoveParticipant: ((MumboParticipant) -> Void)?
    let onPresentMovePicker: ((MumboParticipant) -> Void)?
    let onDropParticipant: ((MumboDraggedParticipant) -> Bool)?
    let isDragEnabled: Bool
    let onToggleServerMute: ((MumboParticipant) -> Void)?
    let onToggleServerDeafen: ((MumboParticipant) -> Void)?
    let onTogglePrioritySpeaker: ((MumboParticipant) -> Void)?
    let onKickParticipant: ((MumboParticipant) -> Void)?
    let onBanParticipant: ((MumboParticipant) -> Void)?
    let onResetParticipantBio: ((MumboParticipant) -> Void)?
    let socialPreferences: [String: ParticipantSocialPreference]
    let onSetParticipantFriend: ((String, Bool) -> Void)?
    let onSetParticipantIgnored: ((String, Bool) -> Void)?
    let onSetParticipantNote: ((String, String?) -> Void)?
    let unreadCount: Int
    var unreadMentionCount: Int = 0
    let liveStreamCount: Int
    let onGoLive: (() -> Void)?
    let onWatchLive: (() -> Void)?
    let onSendDirectMessage: ((MumboParticipant) -> Void)?
    let onToggleIgnoreParticipant: ((MumboParticipant) -> Void)?
    let isParticipantIgnored: ((String) -> Bool)?
    let isPriorityDuckingEnabled: Bool
    let audioTelemetry: MumboAudioTelemetryStore?
    let avatarServerKey: String
    let avatarIdentity: String
    let sessionScopeGeneration: UInt64
    let userProfilesByID: [String: MumboUserProfile]
    let avatarVersionsByID: [String: String]
    let onLoadUserProfile: ((String) async throws -> MumboUserProfile)?
    let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    let onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)?
    let audioMixContext: MumboChannelTreeAudioMixContext?

    @State private var isDropTargeted: Bool = false
    @State private var lastTapUptime: TimeInterval = 0

    private var isHighlightedForDrop: Bool {
        isMoveTarget || isDropTargeted
    }

    private var presentation: MumboChannelRowPresentation {
        MumboChannelRowPresentation.resolve(for: node.presentationKind, isCollapsed: isCollapsed)
    }

    private var isRowHighlighted: Bool {
        isActive || isSelected || isHighlightedForDrop || isSwitchingTarget
    }

    private var leadingIconColor: Color {
        if isActive { return .green }
        if isSwitchingTarget { return Color.accentColor }
        switch presentation.kind {
        case .categoryFolder:
            return .secondary.opacity(0.88)
        case .restrictedChannel:
            return .secondary.opacity(0.76)
        case .channel, .passwordChannel:
            return .secondary
        }
    }

    private var titleColor: Color {
        if isActive { return .green }
        if isSwitchingTarget { return Color.accentColor }
        return presentation.usesSecondaryTitle ? .secondary : .primary
    }

    private var rowOpacity: Double {
        if isHidden {
            return min(presentation.restingRowOpacity, 0.55)
        }
        return presentation.restingRowOpacity
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Spacer().frame(width: CGFloat(depth) * MumboChannelMetrics.indentUnit)

                if !node.children.isEmpty {
                    Button(action: onToggleCollapse) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: MumboChannelMetrics.arrowSize, weight: .bold))
                            .foregroundStyle(.secondary.opacity(presentation.kind.isCategoryFolder ? 0.85 : 1.0))
                            .rotationEffect(
                                .degrees(MumboMotionTokens.disclosureChevronDegrees(isExpanded: !isCollapsed))
                            )
                            .animation(
                                MumboMotionTokens.interactivePress(reduceMotion: reduceMotion),
                                value: isCollapsed
                            )
                            .frame(width: MumboChannelMetrics.arrowWidth, height: MumboChannelMetrics.contentHeight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isCollapsed ? "Expand \(node.channel.name)" : "Collapse \(node.channel.name)")
                } else {
                    Color.clear.frame(width: MumboChannelMetrics.arrowWidth, height: MumboChannelMetrics.contentHeight)
                }

                Image(systemName: presentation.leadingSystemImage)
                    .font(.system(
                        size: MumboChannelMetrics.channelIconSize + presentation.leadingIconSizeDelta,
                        weight: presentation.leadingIconWeight
                    ))
                    .foregroundStyle(leadingIconColor)
                    .frame(width: MumboChannelMetrics.channelIconWidth, height: MumboChannelMetrics.contentHeight)
                    .accessibilityLabel(presentation.kind == .channel || presentation.kind == .passwordChannel ? "" : presentation.kind.accessibilityLabel)
                    .accessibilityHidden(presentation.kind == .channel || presentation.kind == .passwordChannel)
                    .help(presentation.kind == .restrictedChannel ? "Restricted: enter permission denied" : "")

                Text(node.channel.name)
                    .font(.system(
                        size: MumboChannelMetrics.fontSize + presentation.titleFontSizeDelta,
                        weight: presentation.titleWeight
                    ))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Spacer(minLength: 4)

                if let channelSwitchStore {
                    LiveChannelSwitchRowIndicator(
                        switchStore: channelSwitchStore,
                        channelID: node.channel.id
                    )
                } else if isSwitchingTarget {
                    ChannelRowSwitchingIndicator(progress: switchProgress)
                }

                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("Pinned channel")
                        .help("Pinned locally")
                }
                if isHidden {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Hidden channel")
                        .help("Hidden locally")
                }
                if node.channel.isTemporary {
                    Image(systemName: "clock")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Temporary channel")
                        .help("Temporary channel")
                }
                if presentation.showsTrailingPasswordBadge {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Password required")
                        .help("Password required to join")
                }
                if presentation.showsTrailingRestrictedBadge {
                    Image(systemName: "lock.slash.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Restricted channel")
                        .help("Restricted: enter permission denied")
                }
                if node.channel.isE2EEEnabled {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                        .accessibilityLabel("E2EE Enabled")
                        .help("End-to-end encrypted (\(node.channel.effectiveE2EEMode.rawValue))")
                }
                if node.channel.isScreenShareAllowed {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Screen sharing allowed")
                        .help("Screen sharing enabled")
                }
                if node.channel.isVideoAllowed {
                    Image(systemName: "video.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Video allowed")
                        .help("Camera video enabled")
                }

                HStack(spacing: 4) {
                    if liveStreamCount > 0 {
                        LiveStreamChannelBadge(count: liveStreamCount)
                            .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    }

                    if unreadMentionCount > 0 {
                        MumboMentionBadgeView(count: unreadMentionCount)
                            .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                    }

                    if unreadCount > 0 {
                        Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .contentTransition(.numericText())
                            .padding(.horizontal, unreadCount < 10 ? 0 : 5)
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Color.red, in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                            .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                            .accessibilityLabel("\(unreadCount) unread messages")
                    }
                }
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: liveStreamCount)
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: unreadMentionCount)
                .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: unreadCount)

                if node.channel.maxUsers > 0 {
                    Text("\(participants.count)/\(node.channel.maxUsers)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(participants.count >= node.channel.maxUsers ? .red : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                        .background(Color.primary.opacity(0.12), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else if !participants.isEmpty {
                    Text("\(participants.count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                        .background(Color.primary.opacity(0.12), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
            .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
            .frame(minHeight: MumboChannelMetrics.contentHeight)
            .modifier(
                ChannelRowSurfaceModifier(
                    usesGlassRowWhenUnselected: presentation.usesGlassRowWhenUnselected,
                    isHighlighted: isRowHighlighted,
                    highlightColor: (isHighlightedForDrop || isSwitchingTarget) ? .accentColor : (isActive ? .blue : .gray)
                )
            )
            .background {
                if let channelSwitchStore {
                    LiveChannelSwitchRowTint(
                        switchStore: channelSwitchStore,
                        channelID: node.channel.id,
                        suppressTint: isActive || isSelected || isHighlightedForDrop
                    )
                }
            }
            .padding(.top, presentation.topPadding)
            .animation(
                reduceMotion ? nil : .easeInOut(duration: ChannelSwitchVisualTokens.transitionFadeDuration),
                value: isSwitchingTarget
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : (isMoveTarget ? Color.accentColor.opacity(0.65) : .clear),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 1.75 : 1.25, dash: isDropTargeted ? [] : [5, 3])
                    )
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isDropTargeted
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isMoveTarget
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isSelected
            )
            .contentShape(Rectangle())
            .opacity(rowOpacity)
            .help(presentation.kind == .categoryFolder ? "Category folder — click to \(isCollapsed ? "expand" : "collapse")" : "")
            .dropDestination(for: MumboDraggedParticipant.self) { items, _ in
                guard let payload = items.first, payload.canDrop(onto: node.channel.id) else {
                    return false
                }
                return onDropParticipant?(payload) ?? false
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .onTapGesture {
                let now = ProcessInfo.processInfo.systemUptime
                #if os(macOS)
                let interval = max(0.25, min(0.60, NSEvent.doubleClickInterval))
                #else
                let interval: TimeInterval = 0.35
                #endif
                let decision = MumboChannelRowPresentation.resolveTap(
                    kind: presentation.kind,
                    lastTapUptime: lastTapUptime,
                    now: now,
                    doubleClickInterval: interval
                )
                lastTapUptime = decision.nextLastTapUptime
                switch decision.action {
                case .select:
                    // Select immediately at 0ms so chat preview switches without waiting for double-click.
                    onSelect()
                case .selectAndJoin:
                    onSelect()
                    onJoin()
                case .toggleCollapse:
                    onToggleCollapse()
                }
            }
            .contextMenu {
                if presentation.showsJoinMenuAction {
                    Button(action: onJoin) {
                        Label(isActive ? "Rejoin Channel" : "Join Channel", systemImage: "phone.connection")
                    }
                }
                if isActive, let onGoLive {
                    Button(action: onGoLive) {
                        Label("Go Live…", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(!node.channel.isScreenShareAllowed && !node.channel.isE2EEEnabled)
                }
                if liveStreamCount > 0, let onWatchLive {
                    Button(action: onWatchLive) {
                        Label("Watch Live", systemImage: "play.tv.fill")
                    }
                }
                if let onShowInfo {
                    Button(action: onShowInfo) {
                        Label("Channel Info…", systemImage: "info.circle")
                    }
                }
                if let onTogglePin {
                    Button(action: onTogglePin) {
                        Label(isPinned ? "Unpin Channel" : "Pin Channel", systemImage: isPinned ? "pin.slash" : "pin")
                    }
                }
                if let onToggleHide {
                    Button(action: onToggleHide) {
                        Label(isHidden ? "Unhide Channel" : "Hide Channel", systemImage: isHidden ? "eye" : "eye.slash")
                    }
                    .disabled(isRoot && !isHidden)
                }
                if onEdit != nil || onCreateSubchannel != nil {
                    Divider()
                }
                if let onEdit {
                    Button(action: onEdit) {
                        Label("Edit Channel…", systemImage: "pencil")
                    }
                }
                if let onOpenACL {
                    Button(action: onOpenACL) {
                        Label("Roles & ACL…", systemImage: "shield.lefthalf.filled")
                    }
                    .disabled(!canManageACL)
                }
                if let onOpenE2EE {
                    Button(action: onOpenE2EE) {
                        Label("E2EE Settings…", systemImage: "lock.shield")
                    }
                }
                if let onCreateSubchannel {
                    Button(action: onCreateSubchannel) {
                        Label("Create Sub-channel", systemImage: "plus.circle")
                    }
                }
                if let onCopyChannelLink {
                    Button(action: onCopyChannelLink) {
                        Label("Copy Channel Invite Link", systemImage: "link")
                    }
                }
                if let onDelete {
                    Divider()
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete Channel", systemImage: "trash")
                    }
                    .disabled(!deletable)
                }
            }

            ForEach(participants) { participant in
                UserRowView(
                    participant: participant,
                    depth: depth,
                    socialPreference: participant.isSelf ? .default : (socialPreferences[participant.id] ?? .default),
                    activePopoverKind: Binding(
                        get: {
                            guard let target = activeUserPopover, target.participantID == participant.id else {
                                return nil
                            }
                            return target.kind
                        },
                        set: { kind in
                            if let kind {
                                activeUserPopover = UserPopoverTarget(participantID: participant.id, kind: kind)
                            } else if activeUserPopover?.participantID == participant.id {
                                activeUserPopover = nil
                            }
                        }
                    ),
                    audioTelemetry: audioTelemetry,
                    avatarServerKey: avatarServerKey,
                    avatarIdentity: avatarIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    userProfile: userProfilesByID[participant.id],
                    avatarVersionKey: avatarVersionsByID[participant.id],
                    onLoadUserProfile: onLoadUserProfile,
                    onLoadUserAvatar: onLoadUserAvatar,
                    onResetUserBio: onResetUserBio,
                    onSetVolume: onSetParticipantVolume.map { handler in
                        { volume in handler(participant.id, volume) }
                    },
                    onSetLocalMuted: onSetParticipantLocalMuted.map { handler in
                        { muted in handler(participant.id, muted) }
                    },
                    onResetAudio: onResetParticipantAudio.map { handler in
                        { handler(participant.id) }
                    },
                    onOpenAudioMixer: onOpenAudioMixer.map { handler in
                        { handler(participant) }
                    },
                    canModerate: canModerate,
                    canMove: canMoveParticipant?(participant, participant.channelID, nil) ?? (participant.isSelf || canModerate),
                    isDragEnabled: isDragEnabled,
                    onBeginMove: onBeginMoveParticipant.map { handler in
                        { handler(participant) }
                    },
                    onPresentMovePicker: onPresentMovePicker.map { handler in
                        { handler(participant) }
                    },
                    onToggleServerMute: onToggleServerMute.map { handler in
                        { handler(participant) }
                    },
                    onToggleServerDeafen: onToggleServerDeafen.map { handler in
                        { handler(participant) }
                    },
                    onTogglePrioritySpeaker: onTogglePrioritySpeaker.map { handler in
                        { handler(participant) }
                    },
                    onKick: onKickParticipant.map { handler in
                        { handler(participant) }
                    },
                    onBan: onBanParticipant.map { handler in
                        { handler(participant) }
                    },
                    onResetBio: onResetParticipantBio.map { handler in
                        { handler(participant) }
                    },
                    onSetFriend: onSetParticipantFriend.map { handler in
                        { isFriend in handler(participant.id, isFriend) }
                    },
                    onSetIgnored: onSetParticipantIgnored.map { handler in
                        { isIgnored in handler(participant.id, isIgnored) }
                    },
                    onSetNote: onSetParticipantNote.map { handler in
                        { note in handler(participant.id, note) }
                    },
                    isIgnored: isParticipantIgnored?(participant.id) ?? false,
                    onSendDirectMessage: onSendDirectMessage.map { handler in
                        { handler(participant) }
                    },
                    onToggleIgnore: onToggleIgnoreParticipant.map { handler in
                        { handler(participant) }
                    },
                    isPriorityDuckingEnabled: isPriorityDuckingEnabled,
                    audioMixContext: audioMixContext
                )
            }
        }
    }
}

private struct UserRowView: View {
    let participant: MumboParticipant
    let depth: Int
    let socialPreference: ParticipantSocialPreference
    @Binding var activePopoverKind: UserRowPopoverKind?
    let audioTelemetry: MumboAudioTelemetryStore?
    let avatarServerKey: String
    let avatarIdentity: String
    let sessionScopeGeneration: UInt64
    let userProfile: MumboUserProfile?
    let avatarVersionKey: String?
    let onLoadUserProfile: ((String) async throws -> MumboUserProfile)?
    let onLoadUserAvatar: ((String, String?) async throws -> Data?)?
    let onResetUserBio: ((String, String?, String) async throws -> MumboAdminResetUserBioResponse)?
    let onSetVolume: ((Double) -> Void)?
    let onSetLocalMuted: ((Bool) -> Void)?
    let onResetAudio: (() -> Void)?
    let onOpenAudioMixer: (() -> Void)?
    let canModerate: Bool
    let canMove: Bool
    let isDragEnabled: Bool
    let onBeginMove: (() -> Void)?
    let onPresentMovePicker: (() -> Void)?
    let onToggleServerMute: (() -> Void)?
    let onToggleServerDeafen: (() -> Void)?
    let onTogglePrioritySpeaker: (() -> Void)?
    let onKick: (() -> Void)?
    let onBan: (() -> Void)?
    let onResetBio: (() -> Void)?
    let onSetFriend: ((Bool) -> Void)?
    let onSetIgnored: ((Bool) -> Void)?
    let onSetNote: ((String?) -> Void)?
    let isIgnored: Bool
    let onSendDirectMessage: (() -> Void)?
    let onToggleIgnore: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    let isPriorityDuckingEnabled: Bool
    let audioMixContext: MumboChannelTreeAudioMixContext?

    private var indentWidth: CGFloat {
        CGFloat(depth) * MumboChannelMetrics.indentUnit + MumboChannelMetrics.arrowWidth + 10
    }

    private var hasAudioControls: Bool {
        !participant.isSelf && (onSetVolume != nil || onSetLocalMuted != nil || onOpenAudioMixer != nil)
    }

    private var hasProfileInspector: Bool {
        onLoadUserProfile != nil || onLoadUserAvatar != nil
    }

    private var hasSocialControls: Bool {
        !participant.isSelf && (onSetFriend != nil || onSetIgnored != nil || onSetNote != nil)
    }

    private var isFriendHighlighted: Bool {
        !participant.isSelf && socialPreference.isFriend && !socialPreference.isIgnored
    }

    private var displayLabel: String {
        participant.isSelf
            ? participant.displayName
            : socialPreference.resolvedDisplayLabel(serverDisplayName: participant.displayName)
    }

    private var isStaticPreviewTalking: Bool {
        guard audioTelemetry == nil else { return false }
        return ChannelTreeTalkingStateResolver.isTalking(
            participant: participant,
            audioTelemetry: nil,
            allowStaticPreviewTalkingState: true
        )
    }

    private var nameForegroundColor: Color {
        if participant.isSelf {
            return Color.mumboSelfAccent(for: colorScheme)
        }
        if isStaticPreviewTalking {
            return Color.green
        }
        if socialPreference.isIgnored {
            return Color.secondary
        }
        if isFriendHighlighted {
            return Color.pink
        }
        return Color.primary
    }

    private var rowBackgroundFill: Color {
        if isFriendHighlighted && !isStaticPreviewTalking {
            return Color.pink.opacity(0.08)
        }
        return .clear
    }

    private var rowBorderStroke: Color {
        if isFriendHighlighted && !isStaticPreviewTalking {
            return Color.pink.opacity(0.24)
        }
        return .clear
    }

    var body: some View {
        HStack(spacing: 6) {
            Spacer().frame(width: indentWidth)

            if let audioTelemetry {
                LiveTalkingAvatarRowView(
                    audioTelemetry: audioTelemetry,
                    participant: participant,
                    serverKey: avatarServerKey,
                    identity: avatarIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionKey: avatarVersionKey,
                    loadAvatar: onLoadUserAvatar
                )
            } else {
                TalkingAvatarView(
                    userID: participant.id,
                    displayName: participant.displayName,
                    isTalking: isStaticPreviewTalking,
                    serverKey: avatarServerKey,
                    identity: avatarIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionKey: avatarVersionKey,
                    loadAvatar: onLoadUserAvatar
                )
                .equatable()
            }

            Text(displayLabel)
                .font(.system(size: MumboChannelMetrics.fontSize, weight: isStaticPreviewTalking ? .semibold : .medium))
                .foregroundStyle(nameForegroundColor)
                .lineLimit(1)
                .truncationMode(.tail)

            if isFriendHighlighted {
                Image(systemName: "heart.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.pink)
                    .accessibilityLabel("Friend")
                    .help("Local Friend")
            }

            if !participant.isSelf, let note = socialPreference.note {
                Image(systemName: "note.text")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Custom note: \(note)")
                    .help("Note: \(note)")
            }

            if isIgnored {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Ignored user")
                    .help("Messages from this user are hidden")
            }

            if participant.isPrioritySpeaker {
                Image(systemName: "star.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Priority Speaker")
                    .help("Priority Speaker")
            }

            if !participant.isSelf && abs(participant.localVolume - 1.0) > 0.01 {
                Text("\(Int((participant.localVolume * 100).rounded()))%")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(participant.localVolume > 1.0 ? .orange : .gray)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }

            Spacer()

            statusIcons
        }
        .padding(.vertical, 2)
        .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
        .opacity(socialPreference.isIgnored ? 0.62 : 1.0)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(rowBackgroundFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(rowBorderStroke, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .modifier(
            ConditionalParticipantDragModifier(
                isEnabled: isDragEnabled && canMove,
                participant: participant
            )
        )
        .onTapGesture {
            if hasAudioControls {
                activePopoverKind = .audio
            } else if hasProfileInspector {
                activePopoverKind = .profile
            } else if onSetNote != nil && !participant.isSelf {
                activePopoverKind = .note
            }
        }
        .popover(item: $activePopoverKind) { kind in
            switch kind {
            case .audio:
                UserAudioSettingsPopover(
                    participant: participant,
                    socialPreference: socialPreference,
                    isPriorityDuckingEnabled: isPriorityDuckingEnabled,
                    onSetVolume: { onSetVolume?($0) },
                    onSetLocalMuted: { onSetLocalMuted?($0) },
                    onResetAudio: {
                        if let onResetAudio {
                            onResetAudio()
                        } else {
                            onSetVolume?(ParticipantAudioPreference.defaultVolume)
                            onSetLocalMuted?(false)
                        }
                    },
                    onOpenAudioMixer: onOpenAudioMixer.map { handler in
                        {
                            activePopoverKind = nil
                            handler()
                        }
                    },
                    onOpenProfile: hasProfileInspector ? {
                        activePopoverKind = .profile
                    } : nil,
                    onSetFriend: onSetFriend,
                    onSetIgnored: onSetIgnored,
                    onSetNote: onSetNote,
                    audioMixContext: audioMixContext
                )
            case .note:
                UserNoteEditorPopover(
                    participant: participant,
                    initialNote: socialPreference.note,
                    onSaveNote: { updated in
                        onSetNote?(updated)
                        activePopoverKind = nil
                    },
                    onCancel: {
                        activePopoverKind = nil
                    }
                )
            case .profile:
                UserProfileInspectorPopover(
                    participant: participant,
                    initialProfile: userProfile,
                    serverKey: avatarServerKey,
                    identity: avatarIdentity,
                    sessionScopeGeneration: sessionScopeGeneration,
                    avatarVersionKey: avatarVersionKey,
                    onLoadProfile: onLoadUserProfile,
                    onLoadAvatar: onLoadUserAvatar,
                    onSendDirectMessage: onSendDirectMessage.map { handler in
                        {
                            activePopoverKind = nil
                            handler()
                        }
                    },
                    onOpenAudioSettings: hasAudioControls ? {
                        activePopoverKind = .audio
                    } : nil,
                    onResetUserBio: onResetUserBio
                )
            }
        }
        .contextMenu {
            if hasProfileInspector {
                Button {
                    activePopoverKind = .profile
                } label: {
                    Label("Profile…", systemImage: "person.crop.circle")
                }
            }
            if !participant.isSelf, let onSendDirectMessage {
                Button {
                    onSendDirectMessage()
                } label: {
                    Label("Direct Message", systemImage: "envelope")
                }
            }
            if hasSocialControls {
                if let onSetFriend {
                    Button {
                        onSetFriend(!socialPreference.isFriend)
                    } label: {
                        Label(
                            socialPreference.isFriend ? "Remove Friend" : "Add Friend",
                            systemImage: socialPreference.isFriend ? "heart.slash" : "heart"
                        )
                    }
                }
                if let onSetNote {
                    Button {
                        activePopoverKind = .note
                    } label: {
                        Label(
                            socialPreference.note == nil ? "Add Note…" : "Edit Note…",
                            systemImage: "note.text"
                        )
                    }
                    if socialPreference.note != nil {
                        Button {
                            onSetNote(nil)
                        } label: {
                            Label("Clear Note", systemImage: "xmark.circle")
                        }
                    }
                }
                if let onSetIgnored {
                    Divider()
                    Button(role: socialPreference.isIgnored ? nil : .destructive) {
                        onSetIgnored(!socialPreference.isIgnored)
                    } label: {
                        Label(
                            socialPreference.isIgnored ? "Unignore User" : "Ignore User",
                            systemImage: socialPreference.isIgnored ? "eye" : "eye.slash"
                        )
                    }
                } else if let onToggleIgnore {
                    Divider()
                    Button(role: isIgnored ? nil : .destructive) {
                        onToggleIgnore()
                    } label: {
                        Label(
                            isIgnored ? "Unignore User" : "Ignore User",
                            systemImage: isIgnored ? "eye" : "eye.slash"
                        )
                    }
                }
            } else if !participant.isSelf, let onToggleIgnore {
                Button(role: isIgnored ? nil : .destructive) {
                    onToggleIgnore()
                } label: {
                    Label(
                        isIgnored ? "Unignore Messages" : "Ignore Messages",
                        systemImage: isIgnored ? "eye" : "eye.slash"
                    )
                }
            }
            if hasAudioControls {
                if hasSocialControls {
                    Divider()
                }
                Button {
                    onSetLocalMuted?(!participant.isLocalMuted)
                } label: {
                    let unmuteLabel = socialPreference.isIgnored
                        ? "Unmute Locally (Override)"
                        : "Unmute Locally"
                    Label(
                        participant.isLocalMuted ? unmuteLabel : "Local Mute",
                        systemImage: participant.isLocalMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                    )
                }
                Button {
                    activePopoverKind = .audio
                } label: {
                    Label("Audio Settings…", systemImage: "slider.horizontal.3")
                }
            }
            if canMove, (onPresentMovePicker != nil || onBeginMove != nil) {
                if hasAudioControls || hasSocialControls {
                    Divider()
                }
                Button {
                    if let onPresentMovePicker {
                        onPresentMovePicker()
                    } else {
                        onBeginMove?()
                    }
                } label: {
                    Label("Move to Channel…", systemImage: "arrow.right.arrow.left")
                }
                .accessibilityLabel("Move \(participant.displayName) to channel")
            }
            if canModerate {
                if hasAudioControls || (canMove && (onPresentMovePicker != nil || onBeginMove != nil)) {
                    Divider()
                }
                if !participant.isSelf, let onToggleServerMute {
                    Button(action: onToggleServerMute) {
                        Label(
                            participant.isServerDeafened
                                ? "Server Muted (Deafened)"
                                : (participant.isServerMuted ? "Remove Server Mute" : "Server Mute"),
                            systemImage: participant.isServerMuted ? "mic.fill" : "mic.slash.fill"
                        )
                    }
                    .disabled(participant.isServerDeafened)
                }
                if !participant.isSelf, let onToggleServerDeafen {
                    Button(action: onToggleServerDeafen) {
                        Label(
                            participant.isServerDeafened ? "Remove Server Deafen" : "Server Deafen",
                            systemImage: participant.isServerDeafened ? "speaker.wave.2.fill" : "speaker.slash.fill"
                        )
                    }
                }
                if let onTogglePrioritySpeaker {
                    Button(action: onTogglePrioritySpeaker) {
                        Label(
                            participant.isPrioritySpeaker ? "Remove Priority Speaker" : "Grant Priority Speaker",
                            systemImage: participant.isPrioritySpeaker ? "star.slash" : "star.fill"
                        )
                    }
                }
                if !participant.isSelf {
                    Divider()
                    if let onResetBio {
                        Button(role: .destructive, action: onResetBio) {
                            Label("Reset User Bio…", systemImage: "text.badge.xmark")
                        }
                    }
                    if let onKick {
                        Button(role: .destructive, action: onKick) {
                            Label("Kick Participant…", systemImage: "person.fill.xmark")
                        }
                    }
                    if let onBan {
                        Button(role: .destructive, action: onBan) {
                            Label("Ban Participant…", systemImage: "hand.raised.slash.fill")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var statusIcons: some View {
        HStack(spacing: 4) {
            if !participant.isSelf && socialPreference.isIgnored {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Ignored user")
                    .help(
                        socialPreference.ignoreVoiceUnmuteOverride
                            ? "Ignored (chat hidden; voice manually unmuted)"
                            : "Ignored (chat hidden and locally muted)"
                    )
            }
            if participant.isLocalMuted {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Locally muted")
                    .help("Locally muted")
            }
            if participant.isServerDeafened {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue)
                    .accessibilityLabel("Deafened by server moderator")
                    .help("Deafened by server moderator")
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue)
                    .accessibilityLabel("Muted by server moderator")
                    .help("Muted by server moderator")
            } else if participant.isServerMuted {
                if participant.isDeafened {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .accessibilityLabel("Self-deafened")
                        .help("Self-deafened")
                }
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue)
                    .accessibilityLabel("Muted by server moderator")
                    .help("Muted by server moderator")
            } else if participant.isDeafened {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .accessibilityLabel("Self-deafened")
                    .help("Self-deafened")
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .accessibilityLabel("Self-muted")
                    .help("Self-muted")
            } else if participant.isMuted {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Self-muted")
                    .help("Self-muted")
            }
        }
    }
}

private struct ConditionalParticipantDragModifier: ViewModifier {
    let isEnabled: Bool
    let participant: MumboParticipant

    func body(content: Content) -> some View {
        if isEnabled {
            content.draggable(
                MumboDraggedParticipant(
                    participantID: participant.id,
                    sourceChannelID: participant.channelID
                )
            ) {
                HStack(spacing: 6) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(participant.displayName)
                        .font(.system(size: MumboChannelMetrics.fontSize, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                )
                .accessibilityLabel("Move \(participant.displayName) to channel")
            }
        } else {
            content
        }
    }
}

private struct LiveTalkingAvatarRowView: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let participant: MumboParticipant
    let serverKey: String
    let identity: String
    let sessionScopeGeneration: UInt64
    let avatarVersionKey: String?
    let loadAvatar: ((String, String?) async throws -> Data?)?

    private var isTalking: Bool {
        ChannelTreeTalkingStateResolver.isTalking(
            participant: participant,
            audioTelemetry: audioTelemetry
        )
    }

    var body: some View {
        TalkingAvatarView(
            userID: participant.id,
            displayName: participant.displayName,
            isTalking: isTalking,
            serverKey: serverKey,
            identity: identity,
            sessionScopeGeneration: sessionScopeGeneration,
            avatarVersionKey: avatarVersionKey,
            loadAvatar: loadAvatar
        )
        .equatable()
    }
}

private struct TalkingAvatarView: View, Equatable {
    static func == (lhs: TalkingAvatarView, rhs: TalkingAvatarView) -> Bool {
        lhs.userID == rhs.userID
            && lhs.displayName == rhs.displayName
            && lhs.isTalking == rhs.isTalking
            && lhs.serverKey == rhs.serverKey
            && lhs.identity == rhs.identity
            && lhs.sessionScopeGeneration == rhs.sessionScopeGeneration
            && lhs.avatarVersionKey == rhs.avatarVersionKey
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let userID: String
    let displayName: String
    let isTalking: Bool
    let serverKey: String
    let identity: String
    let sessionScopeGeneration: UInt64
    let avatarVersionKey: String?
    let loadAvatar: ((String, String?) async throws -> Data?)?

    var body: some View {
        if let loadAvatar {
            MumboAvatarView(
                userID: userID,
                displayName: displayName,
                size: MumboChannelMetrics.contentHeight,
                serverKey: serverKey,
                identity: identity,
                sessionScopeGeneration: sessionScopeGeneration,
                versionKey: avatarVersionKey,
                isTalking: isTalking,
                usesBarePlaceholder: MumboTalkingAvatarStyle.usesBarePlaceholder,
                loadAvatar: loadAvatar
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isTalking)
        } else {
            Image(systemName: "person.fill")
                .font(.system(size: MumboChannelMetrics.iconSize, weight: .semibold))
                .foregroundStyle(isTalking ? Color.green : .secondary)
                .shadow(
                    color: isTalking ? Color.green.opacity(MumboTalkingAvatarStyle.silhouetteGlowOpacity) : .clear,
                    radius: isTalking ? MumboTalkingAvatarStyle.glowRadius : 0
                )
                .frame(width: MumboChannelMetrics.contentHeight, height: MumboChannelMetrics.contentHeight, alignment: .center)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isTalking)
        }
    }
}

private struct UserNoteEditorPopover: View {
    let participant: MumboParticipant
    let initialNote: String?
    let onSaveNote: (String?) -> Void
    let onCancel: () -> Void

    @State private var draftNote: String

    init(
        participant: MumboParticipant,
        initialNote: String?,
        onSaveNote: @escaping (String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.participant = participant
        self.initialNote = initialNote
        self.onSaveNote = onSaveNote
        self.onCancel = onCancel
        _draftNote = State(initialValue: initialNote ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "note.text")
                    .foregroundStyle(Color.accentColor)
                Text("Note for \(participant.displayName)")
                    .font(.headline)
                    .lineLimit(1)
            }

            TextField("Custom note (e.g. Raid Leader)", text: $draftNote)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onSaveNote(draftNote)
                }

            HStack {
                Text("Clearing the note reverts to \(participant.displayName).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Text("\(min(draftNote.count, ParticipantSocialPreference.maxNoteLength))/\(ParticipantSocialPreference.maxNoteLength)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                if initialNote != nil || !draftNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Clear Note", role: .destructive) {
                        draftNote = ""
                        onSaveNote(nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Save") {
                    onSaveNote(draftNote)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

private struct UserAudioSettingsPopover: View {
    let participant: MumboParticipant
    let socialPreference: ParticipantSocialPreference
    let isPriorityDuckingEnabled: Bool
    let onSetVolume: (Double) -> Void
    let onSetLocalMuted: (Bool) -> Void
    let onResetAudio: () -> Void
    let onOpenAudioMixer: (() -> Void)?
    let onOpenProfile: (() -> Void)?
    let onSetFriend: ((Bool) -> Void)?
    let onSetIgnored: ((Bool) -> Void)?
    let onSetNote: ((String?) -> Void)?
    let audioMixContext: MumboChannelTreeAudioMixContext?

    @State private var volume: Double
    @State private var isLocalMuted: Bool
    @State private var isFriend: Bool
    @State private var isIgnored: Bool
    @State private var draftNote: String

    init(
        participant: MumboParticipant,
        socialPreference: ParticipantSocialPreference = .default,
        isPriorityDuckingEnabled: Bool = true,
        onSetVolume: @escaping (Double) -> Void,
        onSetLocalMuted: @escaping (Bool) -> Void,
        onResetAudio: @escaping () -> Void = {},
        onOpenAudioMixer: (() -> Void)? = nil,
        onOpenProfile: (() -> Void)? = nil,
        onSetFriend: ((Bool) -> Void)? = nil,
        onSetIgnored: ((Bool) -> Void)? = nil,
        onSetNote: ((String?) -> Void)? = nil,
        audioMixContext: MumboChannelTreeAudioMixContext? = nil
    ) {
        self.participant = participant
        self.socialPreference = socialPreference
        self.isPriorityDuckingEnabled = isPriorityDuckingEnabled
        self.onSetVolume = onSetVolume
        self.onSetLocalMuted = onSetLocalMuted
        self.onResetAudio = onResetAudio
        self.onOpenAudioMixer = onOpenAudioMixer
        self.onOpenProfile = onOpenProfile
        self.onSetFriend = onSetFriend
        self.onSetIgnored = onSetIgnored
        self.onSetNote = onSetNote
        self.audioMixContext = audioMixContext
        _volume = State(initialValue: ParticipantAudioPreference.clampVolume(participant.localVolume))
        _isLocalMuted = State(initialValue: participant.isLocalMuted)
        _isFriend = State(initialValue: socialPreference.isFriend)
        _isIgnored = State(initialValue: socialPreference.isIgnored)
        _draftNote = State(initialValue: socialPreference.note ?? "")
    }

    private var isUnitySnapped: Bool {
        ParticipantAudioPreference.isSnappedToUnity(volume)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "person.fill")
                    .foregroundStyle(isFriend && !isIgnored ? Color.pink : Color.accentColor)
                Text(participant.displayName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if isFriend && !isIgnored {
                    Label("Friend", systemImage: "heart.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.pink)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.pink.opacity(0.14), in: Capsule())
                }
                if participant.isPrioritySpeaker {
                    Label("Priority", systemImage: "star.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.yellow.opacity(0.14), in: Capsule())
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Volume")
                        .font(.subheadline)
                    if isUnitySnapped {
                        Text("100% snap")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(Int((volume * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(volume > 1.0 ? .orange : .secondary)
                }

                Slider(
                    value: Binding(
                        get: { volume },
                        set: { rawValue in
                            let rounded = (rawValue * 100).rounded() / 100
                            let snapped = ParticipantAudioPreference.snapVolume(rounded)
                            volume = snapped
                            onSetVolume(snapped)
                        }
                    ),
                    in: ParticipantAudioPreference.volumeRange
                )
            }

            Toggle(
                "Local Mute",
                isOn: Binding(
                    get: { isLocalMuted },
                    set: { muted in
                        isLocalMuted = muted
                        onSetLocalMuted(muted)
                    }
                )
            )
            .onChange(of: participant.isLocalMuted) { _, updated in
                isLocalMuted = updated
            }

            if isIgnored && !isLocalMuted {
                Text("Manual voice unmute override active while user remains ignored in chat.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if participant.isPrioritySpeaker {
                Text("Priority Speaker — locally muting prevents ducking other participants.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if isPriorityDuckingEnabled {
                Text("Ducking active when a Priority Speaker speaks in this channel.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let audioMixContext {
                Divider()
                MumboPerUserAudioMixSection(
                    state: audioMixContext.controlState(for: participant.id),
                    onSetManualSplit: { split in
                        audioMixContext.onSetManualSplit(participant.id, split)
                    },
                    onSwitchToServerMixed: {
                        audioMixContext.onSwitchToServerMixed()
                    }
                )
            }

            if onSetFriend != nil || onSetIgnored != nil || onSetNote != nil {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    if let onSetFriend {
                        Toggle("Local Friend", isOn: $isFriend)
                            .onChange(of: isFriend) { _, value in
                                onSetFriend(value)
                            }
                    }

                    if let onSetIgnored {
                        Toggle("Ignore User", isOn: $isIgnored)
                            .onChange(of: isIgnored) { _, value in
                                onSetIgnored(value)
                                if value {
                                    isLocalMuted = true
                                }
                            }
                        if isIgnored {
                            Text("Hides channel & PM messages and defaults to local voice mute.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let onSetNote {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("User Note")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                TextField("Add custom note…", text: $draftNote)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        onSetNote(draftNote)
                                    }
                                Button("Save") {
                                    onSetNote(draftNote)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if !draftNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Clear Note", role: .destructive) {
                                    draftNote = ""
                                    onSetNote(nil)
                                }
                                .buttonStyle(.borderless)
                                .font(.caption2)
                            }
                        }
                    }
                }
            }

            Divider()

            if let onOpenAudioMixer {
                Button(action: onOpenAudioMixer) {
                    Label("Open Audio Plugin Mixer", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack {
                if let onOpenProfile {
                    Button(action: onOpenProfile) {
                        Label("Profile…", systemImage: "person.crop.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                Button("Reset 100%") {
                    volume = ParticipantAudioPreference.defaultVolume
                    isLocalMuted = false
                    onResetAudio()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

@MainActor
private final class ChannelScrollEdgeTracker: ObservableObject {
    var isAtTop: Bool = true
}

private struct ChannelPullOffsetObserverModifier: ViewModifier {
    let onPullOffsetChanged: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geo in
                -(geo.contentOffset.y + geo.contentInsets.top)
            } action: { _, pullOffset in
                onPullOffsetChanged(pullOffset)
            }
        } else {
            content.onPreferenceChange(ChannelTreeScrollOffsetPreferenceKey.self) { offset in
                onPullOffsetChanged(offset)
            }
        }
    }
}

#if os(macOS)
/// Zero-hit-test AppKit scroll monitor enabling pull-down-to-reveal and pull-up-to-hide
/// search bar gestures on both trackpads and non-elastic mouse scroll wheels, including
/// when the channel list is shorter than the sidebar viewport.
private struct ChannelSidebarScrollPullOverlay: NSViewRepresentable {
    let isAtTop: () -> Bool
    let onPullOffsetChanged: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isAtTop: isAtTop, onPullOffsetChanged: onPullOffsetChanged)
    }

    func makeNSView(context: Context) -> PassthroughNSView {
        let view = PassthroughNSView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: PassthroughNSView, context: Context) {
        context.coordinator.isAtTop = isAtTop
        context.coordinator.onPullOffsetChanged = onPullOffsetChanged
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: PassthroughNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class PassthroughNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var isAtTop: () -> Bool
        var onPullOffsetChanged: (CGFloat) -> Void
        private weak var hostView: NSView?
        private var monitor: Any?
        private var accumulatedDeltaY: CGFloat = 0
        private var resetWorkItem: DispatchWorkItem?

        init(isAtTop: @escaping () -> Bool, onPullOffsetChanged: @escaping (CGFloat) -> Void) {
            self.isAtTop = isAtTop
            self.onPullOffsetChanged = onPullOffsetChanged
        }

        deinit {
            detach()
        }

        func attach(to view: NSView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                self.handleScrollWheel(event)
                return event
            }
        }

        func detach() {
            resetWorkItem?.cancel()
            resetWorkItem = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            hostView = nil
        }

        private func handleScrollWheel(_ event: NSEvent) {
            guard let hostView,
                  let window = hostView.window,
                  event.window === window else {
                return
            }
            let localPoint = hostView.convert(event.locationInWindow, from: nil)
            guard hostView.bounds.contains(localPoint) else {
                return
            }
            if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                resetWorkItem?.cancel()
                resetWorkItem = nil
                accumulatedDeltaY = 0
                return
            }
            if event.momentumPhase != [] {
                return
            }

            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
            guard abs(dy) > 0.1 else { return }

            if (dy > 0 && accumulatedDeltaY < 0) || (dy < 0 && accumulatedDeltaY > 0) {
                accumulatedDeltaY = 0
            }
            accumulatedDeltaY += dy

            if accumulatedDeltaY >= 24 && isAtTop() {
                accumulatedDeltaY = 0
                onPullOffsetChanged(SidebarSearchState.pullRevealThreshold)
            } else if accumulatedDeltaY <= -18 {
                accumulatedDeltaY = 0
                onPullOffsetChanged(-SidebarSearchState.pullDismissThreshold)
            }

            resetWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.accumulatedDeltaY = 0
            }
            resetWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
    }
}

/// Zero-hit-test AppKit helper that permanently disables `NSScrollView` vertical/horizontal
/// scrollers on the left channel sidebar so SwiftUI/AppKit cannot flash legacy scrollbars
/// or compress channel rows while the search bar animates open or closed.
private struct MacChannelScrollBarSuppressor: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> SuppressorNSView {
        let view = SuppressorNSView()
        let coordinator = context.coordinator
        view.onAttach = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.attachAndSuppress(from: view)
        }
        return view
    }

    func updateNSView(_ nsView: SuppressorNSView, context: Context) {
        context.coordinator.attachAndSuppress(from: nsView)
    }

    static func dismantleNSView(_ nsView: SuppressorNSView, coordinator: Coordinator) {
        nsView.onAttach = nil
        coordinator.detach()
    }

    final class SuppressorNSView: NSView {
        var onAttach: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            onAttach?()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onAttach?()
        }

        override func layout() {
            super.layout()
            onAttach?()
        }
    }

    final class Coordinator {
        private weak var observedScrollView: NSScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var isSuppressing = false

        deinit {
            detach()
        }

        func detach() {
            observations.removeAll()
            observedScrollView = nil
        }

        func attachAndSuppress(from view: NSView) {
            guard let scrollView = resolveScrollView(from: view) else { return }
            if observedScrollView !== scrollView {
                detach()
                observedScrollView = scrollView
                observe(scrollView)
            }
            suppress(scrollView)
        }

        private func resolveScrollView(from view: NSView) -> NSScrollView? {
            if let direct = view.enclosingScrollView {
                return direct
            }
            var cursor = view.superview
            while let current = cursor {
                if let sv = current as? NSScrollView {
                    return sv
                }
                cursor = current.superview
            }
            return nil
        }

        private func observe(_ scrollView: NSScrollView) {
            observations.append(
                scrollView.observe(\.hasVerticalScroller, options: [.new]) { [weak self] sv, _ in
                    self?.suppress(sv)
                }
            )
            observations.append(
                scrollView.observe(\.hasHorizontalScroller, options: [.new]) { [weak self] sv, _ in
                    self?.suppress(sv)
                }
            )
            observations.append(
                scrollView.observe(\.scrollerStyle, options: [.new]) { [weak self] sv, _ in
                    self?.suppress(sv)
                }
            )
            if let verticalScroller = scrollView.verticalScroller {
                observations.append(
                    verticalScroller.observe(\.isHidden, options: [.new]) { [weak self, weak scrollView] _, _ in
                        guard let scrollView else { return }
                        self?.suppress(scrollView)
                    }
                )
            }
        }

        private func suppress(_ scrollView: NSScrollView) {
            guard !isSuppressing else { return }
            isSuppressing = true
            defer { isSuppressing = false }

            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            if scrollView.hasVerticalScroller {
                scrollView.hasVerticalScroller = false
            }
            if scrollView.hasHorizontalScroller {
                scrollView.hasHorizontalScroller = false
            }
            if !scrollView.autohidesScrollers {
                scrollView.autohidesScrollers = true
            }
            if let v = scrollView.verticalScroller {
                if !v.isHidden { v.isHidden = true }
                if v.alphaValue != 0 { v.alphaValue = 0 }
            }
            if let h = scrollView.horizontalScroller {
                if !h.isHidden { h.isHidden = true }
                if h.alphaValue != 0 { h.alphaValue = 0 }
            }
        }
    }
}
#endif

private struct LiveChannelSwitchRowTint: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var switchStore: MumboChannelSwitchStore
    let channelID: String
    let suppressTint: Bool

    var body: some View {
        let isTargeting = !suppressTint && switchStore.transition.isTargeting(channelID: channelID)
        RoundedRectangle(
            cornerRadius: ChannelSwitchVisualTokens.rowHighlightCornerRadius,
            style: .continuous
        )
        .fill(
            isTargeting
                ? Color.accentColor.opacity(colorScheme == .light ? 0.14 : 0.22)
                : .clear
        )
        .animation(
            reduceMotion ? nil : .easeInOut(duration: ChannelSwitchVisualTokens.transitionFadeDuration),
            value: isTargeting
        )
    }
}

extension ChannelRowView: Equatable {
    static func == (lhs: ChannelRowView, rhs: ChannelRowView) -> Bool {
        lhs.node == rhs.node
            && lhs.depth == rhs.depth
            && lhs.isActive == rhs.isActive
            && lhs.isSelected == rhs.isSelected
            && lhs.isMoveTarget == rhs.isMoveTarget
            && lhs.isSwitchingTarget == rhs.isSwitchingTarget
            && lhs.switchProgress == rhs.switchProgress
            && lhs.channelSwitchStore === rhs.channelSwitchStore
            && lhs.isCollapsed == rhs.isCollapsed
            && lhs.isPinned == rhs.isPinned
            && lhs.isHidden == rhs.isHidden
            && lhs.isRoot == rhs.isRoot
            && lhs.participants == rhs.participants
            && lhs.deletable == rhs.deletable
            && lhs.activeUserPopover == rhs.activeUserPopover
            && lhs.canManageACL == rhs.canManageACL
            && lhs.canModerate == rhs.canModerate
            && lhs.isDragEnabled == rhs.isDragEnabled
            && lhs.socialPreferences == rhs.socialPreferences
            && lhs.unreadCount == rhs.unreadCount
            && lhs.unreadMentionCount == rhs.unreadMentionCount
            && lhs.liveStreamCount == rhs.liveStreamCount
            && lhs.isPriorityDuckingEnabled == rhs.isPriorityDuckingEnabled
            && lhs.audioTelemetry === rhs.audioTelemetry
            && lhs.avatarServerKey == rhs.avatarServerKey
            && lhs.avatarIdentity == rhs.avatarIdentity
            && lhs.sessionScopeGeneration == rhs.sessionScopeGeneration
            && lhs.userProfilesByID == rhs.userProfilesByID
            && lhs.avatarVersionsByID == rhs.avatarVersionsByID
            && {
                switch (lhs.audioMixContext, rhs.audioMixContext) {
                case (nil, nil): return true
                case let (l?, r?): return l.hasSameState(as: r)
                default: return false
                }
            }()
    }
}

extension UserRowView: Equatable {
    static func == (lhs: UserRowView, rhs: UserRowView) -> Bool {
        lhs.participant == rhs.participant
            && lhs.depth == rhs.depth
            && lhs.socialPreference == rhs.socialPreference
            && lhs.activePopoverKind == rhs.activePopoverKind
            && lhs.audioTelemetry === rhs.audioTelemetry
            && lhs.avatarServerKey == rhs.avatarServerKey
            && lhs.avatarIdentity == rhs.avatarIdentity
            && lhs.sessionScopeGeneration == rhs.sessionScopeGeneration
            && lhs.userProfile == rhs.userProfile
            && lhs.avatarVersionKey == rhs.avatarVersionKey
            && lhs.canModerate == rhs.canModerate
            && lhs.canMove == rhs.canMove
            && lhs.isDragEnabled == rhs.isDragEnabled
            && lhs.isIgnored == rhs.isIgnored
            && lhs.isPriorityDuckingEnabled == rhs.isPriorityDuckingEnabled
            && {
                switch (lhs.audioMixContext, rhs.audioMixContext) {
                case (nil, nil): return true
                case let (l?, r?): return l.hasSameState(as: r)
                default: return false
                }
            }()
    }
}
