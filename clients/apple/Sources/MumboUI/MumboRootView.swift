import MumboCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Adaptive stateless split-view preserved for compatibility & previews.
public enum MumboSidebarFooterPolicy {
    public static func showsLeaveServerButton(isConnectedToServer: Bool) -> Bool {
        isConnectedToServer
    }

    public static func showsSignInButton(
        isConnectedToServer: Bool,
        isSignedInToServerAccount: Bool,
        isCredentialStoreLocked: Bool
    ) -> Bool {
        isConnectedToServer && !isSignedInToServerAccount && !isCredentialStoreLocked
    }
}

public struct MumboRootView: View {
    public let serverInfo: MumboServerInfo?
    public let channels: [MumboChannel]
    public let participants: [MumboParticipant]
    public let connectionState: VoiceConnectionState
    public let isMuted: Bool
    public let isDeafened: Bool
    public let isRecording: Bool
    public let loopbackMode: MumboLoopbackMode
    public let isLoopbackOutputMuted: Bool
    public let loopbackTelemetry: MumboLoopbackTelemetry?
    public let mcpDebugEndpoint: String?
    public let onSelectChannel: (MumboChannel) -> Void
    public let onToggleMute: () -> Void
    public let onToggleDeafen: () -> Void
    public let onStopLoopback: () -> Void

    @State private var selectedChannelID: String?

    public init(
        serverInfo: MumboServerInfo?,
        channels: [MumboChannel],
        participants: [MumboParticipant] = [],
        connectionState: VoiceConnectionState = .disconnected,
        isMuted: Bool = false,
        isDeafened: Bool = false,
        isRecording: Bool = false,
        loopbackMode: MumboLoopbackMode = .off,
        isLoopbackOutputMuted: Bool = false,
        loopbackTelemetry: MumboLoopbackTelemetry? = nil,
        mcpDebugEndpoint: String? = nil,
        onSelectChannel: @escaping (MumboChannel) -> Void = { _ in },
        onToggleMute: @escaping () -> Void = {},
        onToggleDeafen: @escaping () -> Void = {},
        onStopLoopback: @escaping () -> Void = {}
    ) {
        self.serverInfo = serverInfo
        self.channels = channels
        self.participants = participants
        self.connectionState = connectionState
        self.isMuted = isMuted
        self.isDeafened = isDeafened
        self.isRecording = isRecording
        self.loopbackMode = loopbackMode
        self.isLoopbackOutputMuted = isLoopbackOutputMuted
        self.loopbackTelemetry = loopbackTelemetry
        self.mcpDebugEndpoint = mcpDebugEndpoint
        self.onSelectChannel = onSelectChannel
        self.onToggleMute = onToggleMute
        self.onToggleDeafen = onToggleDeafen
        self.onStopLoopback = onStopLoopback
    }

    private var channelTree: [MumboChannelNode] {
        MumboChannelNode.buildTree(from: channels)
    }

    private var participantsByChannel: [String: [MumboParticipant]] {
        Dictionary(grouping: participants, by: \.channelID)
    }

    private var selectedChannel: MumboChannel? {
        channels.first(where: { $0.id == selectedChannelID })
    }

    public var body: some View {
        NavigationSplitView {
            ChannelTreeView(
                nodes: channelTree,
                activeChannelID: selectedChannelID,
                selectedChannelID: selectedChannelID,
                rootChannelID: serverInfo?.rootChannelID ?? "root",
                participantsByChannel: participantsByChannel,
                onSelectChannel: { channel in
                    selectedChannelID = channel.id
                    onSelectChannel(channel)
                }
            )
            #if os(macOS)
            .navigationTitle("")
            #else
            .navigationTitle(serverInfo?.name ?? "Mumbo")
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    Button(action: onToggleMute) {
                        Label(
                            isMuted ? "Unmute" : "Mute",
                            systemImage: isMuted ? "mic.slash.fill" : "mic.fill"
                        )
                    }
                    Button(action: onToggleDeafen) {
                        Label(
                            isDeafened ? "Undeafen" : "Deafen",
                            systemImage: isDeafened ? "speaker.slash.fill" : "speaker.wave.2.fill"
                        )
                    }
                }
            }
        } detail: {
            VStack(spacing: 0) {
                if loopbackMode.isActive {
                    MumboLoopbackBannerView(
                        mode: loopbackMode,
                        isOutputMuted: isLoopbackOutputMuted,
                        telemetry: loopbackTelemetry,
                        onStop: onStopLoopback
                    )
                }
                if isRecording {
                    MumboRecordingBannerView()
                }
                if let channel = selectedChannel {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .font(.system(size: 40))
                            .foregroundStyle(Color.accentColor)
                        Text(channel.name)
                            .font(.title2.weight(.semibold))
                        if !channel.description.isEmpty {
                            Text(channel.description)
                                .foregroundStyle(.secondary)
                        }
                        Text("Room: \(channel.roomName)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        MumboConnectionBadge(connectionState: connectionState)
                        if let mcpDebugEndpoint, !mcpDebugEndpoint.isEmpty {
                            Text("MCP: \(mcpDebugEndpoint)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondarySystemBackground)
                } else {
                    ContentUnavailableView(
                        "Select a Channel",
                        systemImage: "bubble.left.and.text.bubble.right",
                        description: Text("Choose a channel from the sidebar to join its LiveKit voice room.")
                    )
                }
            }
        }
    }
}

/// Primary destination displayed inside `MumboWorkspaceView`.
public enum MumboWorkspacePage: String, CaseIterable, Equatable, Hashable, Sendable {
    case channels
    case audioMixer
}

/// Primary tab destination displayed on compact-width iOS while connected to a server.
public enum MumboCompactWorkspaceTab: String, CaseIterable, Equatable, Hashable, Sendable {
    case channels
    case messages
}

/// Canonical layout metadata for the simplified server titlebar toolbar.
///
/// - macOS: renders only Mute, Deafen, and Leave (when in a voice channel); secondary
///   actions live in the native macOS Menu Bar (`MumboAppCommands`).
/// - iOS / iPadOS: renders Mute, Deafen, Leave (when in a voice channel), plus a single
///   `More` (`ellipsis.circle`) overflow menu carrying all secondary actions.
public enum MumboMacToolbarLayout {
    public enum PrimaryItem: String, CaseIterable, Equatable, Sendable {
        case deafen
        case mute
        case leave
    }

    public enum CompactPrimaryItem: String, CaseIterable, Equatable, Sendable {
        case deafen
        case mute
        case leave
        case more
    }

    public enum MoreMenuItem: String, CaseIterable, Equatable, Sendable {
        case goLive
        case audioMixer
        case preferences
        case connectionStats
        case moderationConsole
        case toggleHiddenChannels
        case createChannel
        case refresh
        case disconnectFromServer
    }

    public static let pillHeight: CGFloat = 36
    public static let pillRadius: CGFloat = pillHeight / 2
    public static let buttonSlotWidth: CGFloat = pillRadius * 2
    public static let buttonCenterSpacing: CGFloat = pillRadius * 2

    public static func pillWidth(itemCount: Int) -> CGFloat {
        CGFloat(max(0, itemCount)) * buttonSlotWidth
    }

    public static func buttonCenterX(at index: Int) -> CGFloat {
        pillRadius + (CGFloat(index) * buttonCenterSpacing)
    }

    /// Column that hosts the audio pill. Compact width collapses to one column, so the pill
    /// stays with the channel list there; the split layout matches macOS and uses the detail.
    public enum HostColumn: Equatable, Sendable {
        case sidebar
        case detail
    }

    public static func hostColumn(isRegularWidth: Bool) -> HostColumn {
        isRegularWidth ? .detail : .sidebar
    }

    public static let primaryItems: [PrimaryItem] = PrimaryItem.allCases
    public static let compactPrimaryItems: [CompactPrimaryItem] = CompactPrimaryItem.allCases
    public static let moreMenuItems: [MoreMenuItem] = MoreMenuItem.allCases

    public static func visiblePrimaryItems(isVoiceActive: Bool) -> [PrimaryItem] {
        primaryItems.filter { item in
            item == .leave ? isVoiceActive : true
        }
    }

    public static func visibleCompactPrimaryItems(isVoiceActive: Bool) -> [CompactPrimaryItem] {
        compactPrimaryItems.filter { item in
            item == .leave ? isVoiceActive : true
        }
    }
}

/// Canonical fallback layout metrics for iOS / iPadOS voice toolbar controls on iOS 17–25
/// (meeting Apple HIG's `>= 44 pt` minimum touch target and standard iOS toolbar button sizing).
/// On iOS 26+, the voice controls render as standard SwiftUI `Button`s inside a native
/// `ToolbarItemGroup(placement: .primaryAction)` capsule styled directly by the system.
public enum MumboIOSToolbarLayout {
    public static let pillHeight: CGFloat = 44
    public static let pillRadius: CGFloat = pillHeight / 2
    public static let buttonSlotWidth: CGFloat = pillRadius * 2
    public static let buttonCenterSpacing: CGFloat = pillRadius * 2

    public static func pillWidth(itemCount: Int) -> CGFloat {
        CGFloat(max(0, itemCount)) * buttonSlotWidth
    }

    public static func buttonCenterX(at index: Int) -> CGFloat {
        pillRadius + (CGFloat(index) * buttonCenterSpacing)
    }
}

/// Pure, offline-testable choice of the iOS / iPadOS workspace root.
///
/// Regular width keeps one split view mounted across login and logout, as macOS does.
/// Compact width shows Welcome until connected, a native two-tab `TabView` while connected,
/// and the standalone Audio Plugin Mixer whenever `activePage == .audioMixer`.
public enum MumboAdaptiveWorkspaceLayout {
    public enum Root: Equatable, Sendable {
        case splitView
        case compactConnected
        case audioMixer
        case compactWelcome
    }

    public enum Detail: Equatable, Sendable {
        case audioMixer
        case conversation
        case welcome
    }

    public enum DetailToolbar: Equatable, Sendable {
        case none
        case welcome
        case audioControls
    }

    public static func root(
        isConnected: Bool,
        isRegularWidth: Bool,
        activePage: MumboWorkspacePage
    ) -> Root {
        if isRegularWidth { return .splitView }
        if activePage == .audioMixer { return .audioMixer }
        return isConnected ? .compactConnected : .compactWelcome
    }

    public static func detail(isConnected: Bool, activePage: MumboWorkspacePage) -> Detail {
        if activePage == .audioMixer { return .audioMixer }
        return isConnected ? .conversation : .welcome
    }

    public static func detailToolbar(
        isConnected: Bool,
        isRegularWidth: Bool,
        activePage: MumboWorkspacePage
    ) -> DetailToolbar {
        if !isConnected {
            return activePage == .audioMixer ? .none : .welcome
        }
        return MumboMacToolbarLayout.hostColumn(isRegularWidth: isRegularWidth) == .detail
            ? .audioControls
            : .none
    }
}

/// Pure, offline-testable tab routing, badge formatting, and visibility rules for compact iOS (`TabView`).
public enum MumboCompactTabRouter {
    /// Opening a direct message switches compact iOS to the `Messages` tab.
    public static func tabForOpenDirectMessage() -> MumboCompactWorkspaceTab {
        .messages
    }

    /// Tapping "Watch Live" on a channel switches compact iOS to the `Messages` tab.
    public static func tabForWatchLive() -> MumboCompactWorkspaceTab {
        .messages
    }

    /// Opening any notification destination switches compact iOS to the `Messages` tab.
    public static func tabForNotificationDestination(_ destination: MumboNotificationDestination) -> MumboCompactWorkspaceTab {
        switch destination {
        case .channel, .directMessage:
            return .messages
        }
    }

    /// Selecting or joining a channel from the `Channels` tab stays on the current tab (`.channels`).
    public static func tabForChannelSelection(currentTab: MumboCompactWorkspaceTab) -> MumboCompactWorkspaceTab {
        currentTab == .channels ? .channels : currentTab
    }

    /// Disconnecting from a server resets the compact tab back to `Channels`.
    public static func tabOnDisconnect() -> MumboCompactWorkspaceTab {
        .channels
    }

    /// Returning from the connected compact Audio Plugin Mixer lands on `Channels`, matching its Back title.
    public static func tabOnAudioMixerBack() -> MumboCompactWorkspaceTab {
        .channels
    }

    /// Formats the compact `Messages` tab badge from `store.totalUnreadCount`.
    /// Hides the badge (`nil`) when `totalUnreadCount <= 0` and caps at `"99+"`.
    public static func messagesBadgeText(for totalUnreadCount: Int) -> String? {
        guard totalUnreadCount > 0 else { return nil }
        return MumboDirectMessagePolicy.cappedBadgeText(for: totalUnreadCount)
    }

    /// Returns whether the conversation timeline surface is visibly active on screen.
    public static func isConversationSurfaceVisible(
        isRegularWidth: Bool,
        isConnected: Bool,
        activePage: MumboWorkspacePage,
        compactTab: MumboCompactWorkspaceTab
    ) -> Bool {
        if isRegularWidth {
            return activePage == .channels
        }
        guard isConnected else { return true }
        return activePage == .channels && compactTab == .messages
    }
}

/// Pure, offline-testable visibility state machine for the sidebar pull-to-reveal capsule search bar.
public struct SidebarSearchState: Equatable, Sendable {
    public static let pullRevealThreshold: CGFloat = 28.0
    public static let pullDismissThreshold: CGFloat = 18.0

    public static let transitionCooldown: TimeInterval = 0.28

    /// Whether enough time passed since the last reveal/hide to accept another one.
    public static func allowsTransition(now: TimeInterval, lastTransition: TimeInterval) -> Bool {
        now - lastTransition >= transitionCooldown
    }

    public private(set) var isRevealed: Bool
    public private(set) var isFocused: Bool
    public private(set) var query: String

    public init(isRevealed: Bool = false, isFocused: Bool = false, query: String = "") {
        self.isRevealed = isRevealed
        self.isFocused = isFocused
        self.query = query
    }

    public var shouldShowBar: Bool {
        isRevealed || isFocused || !query.isEmpty
    }

    public mutating func handlePullOffset(_ offset: CGFloat) {
        if offset >= Self.pullRevealThreshold {
            isRevealed = true
        } else if offset <= -Self.pullDismissThreshold && query.isEmpty {
            isRevealed = false
            isFocused = false
        }
    }

    public mutating func handleKeyboardFocusInvoke() {
        isRevealed = true
        isFocused = true
    }

    public mutating func handleFocusChanged(_ focused: Bool) {
        isFocused = focused
        if !focused && query.isEmpty {
            isRevealed = false
        }
    }

    public mutating func handleQueryChanged(_ newQuery: String) {
        query = newQuery
        if !newQuery.isEmpty {
            isRevealed = true
        } else if !isFocused {
            isRevealed = false
        }
    }

    public mutating func clearAndDismiss() {
        query = ""
        isFocused = false
        isRevealed = false
    }

    public mutating func dismissIfEmpty() {
        isFocused = false
        if query.isEmpty {
            isRevealed = false
        }
    }
}

private struct MandatoryUpdateBannerHost: View {
    @ObservedObject var updateService: AppUpdateService
    let isVoiceActive: Bool
    let onViewUpdate: () -> Void

    var body: some View {
        if let notice = updateService.mandatoryUpdateNotice {
            MandatoryUpdateBannerView(
                notice: notice,
                isVoiceActive: isVoiceActive,
                onViewUpdate: onViewUpdate
            )
        }
    }
}

/// NeoMumble-styled workspace switching between `WelcomeView`, the connected `NavigationSplitView`,
/// and the standalone `AudioPluginMixerView` page (on iOS/iPadOS; macOS opens a dedicated `Window`).
public struct MumboWorkspaceView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mumboUpdateService) private var updateService
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    #endif

    @State private var selectedChannelID: String?
    @State private var activePage: MumboWorkspacePage
    @StateObject private var modals = WorkspaceModalState()
    @State private var directMessageTarget: MessagesView.DirectMessageTarget?
    @State private var searchState = SidebarSearchState()
    @StateObject private var searchPullCooldown = SidebarSearchPullCooldown()
    @FocusState private var isSearchFocused: Bool
    @StateObject private var welcomeHubState = WelcomeHubState()
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var compactTab: MumboCompactWorkspaceTab = .channels
    #endif
    #if os(macOS)
    #if DEBUG
    @State private var captureGoLiveInitialTab: GoLiveTab = .quickShare
    #endif
    #endif
    private let onWindowReopened: (() -> Void)?
    private let videoViewProvider: any LiveVideoViewProviding

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore? = nil,
        rackManager: AudioPluginRackManager? = nil,
        initialPage: MumboWorkspacePage = .channels,
        videoViewProvider: (any LiveVideoViewProviding)? = nil,
        onWindowReopened: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences ?? MumboPreferencesStore()
        self.rackManager = rackManager ?? .shared
        self._activePage = State(initialValue: initialPage)
        self.videoViewProvider = videoViewProvider ?? OfflinePlaceholderVideoViewProvider()
        self.onWindowReopened = onWindowReopened
    }

    private var rootChannelID: String {
        MumboWorkspaceActions.rootChannelID(in: store)
    }

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    private var isPTTActive: Bool {
        MumboWorkspaceActions.isPTTActive(in: store)
    }

    public var body: some View {
        #if os(macOS) && DEBUG
        let captureGoLiveTab = captureGoLiveInitialTab
        #endif
        MumboWorkspaceStackHost(
            store: store,
            preferences: preferences,
            rackManager: rackManager,
            welcomeHubState: welcomeHubState,
            searchPullCooldown: searchPullCooldown,
            videoViewProvider: videoViewProvider,
            selectedChannelID: $selectedChannelID,
            activePage: $activePage,
            directMessageTarget: $directMessageTarget,
            searchState: $searchState,
            isSearchFocused: $isSearchFocused,
            modals: modals,
            columnVisibility: {
                #if os(iOS)
                $columnVisibility
                #else
                nil
                #endif
            }(),
            compactTab: {
                #if os(iOS)
                $compactTab
                #else
                nil
                #endif
            }(),
            onSetCaptureGoLiveTab: {
                #if os(macOS) && DEBUG
                { captureGoLiveInitialTab = $0 }
                #else
                nil
                #endif
            }()
        )
        .modifier(
            WorkspaceNotificationRoutingModifier(
                store: store,
                isSearchFocused: $isSearchFocused,
                searchState: $searchState,
                selectedChannelID: $selectedChannelID,
                activePage: $activePage,
                directMessageTarget: $directMessageTarget,
                compactTab: {
                    #if os(iOS)
                    $compactTab
                    #else
                    nil
                    #endif
                }(),
                modals: modals,
                onWindowReopened: onWindowReopened
            )
        )
        .modifier(
            WorkspacePrimarySheetsModifier(
                store: store,
                preferences: preferences,
                rackManager: rackManager,
                selectedChannelID: selectedChannelID,
                activePage: $activePage,
                modals: modals,
                captureGoLiveInitialTab: {
                    #if os(macOS) && DEBUG
                    captureGoLiveTab
                    #else
                    .quickShare
                    #endif
                }()
            )
        )
        .modifier(
            WorkspaceChannelModalsModifier(
                store: store,
                selectedChannelID: $selectedChannelID,
                modals: modals
            )
        )
        .modifier(
            WorkspaceConfirmationAlertsModifier(
                store: store,
                modals: modals
            )
        )
    }
}

/// Heap-backed modal/sheet/alert state owned by `MumboWorkspaceView` via `@StateObject`
/// so child hosts and modifiers pass a single reference instead of replicating 18 `Binding` values
/// across `MumboWorkspaceView.Body` (keeping iOS stack frames compact).
@MainActor
private final class WorkspaceModalState: ObservableObject {
    @Published var parentForNewChannel: MumboChannel?
    @Published var channelToEdit: MumboChannel?
    @Published var channelEditInitialTab: ChannelEditSheet.EditorTab = .general
    @Published var showingE2EESettings = false
    @Published var channelForInfo: MumboChannel?
    @Published var channelPendingDelete: MumboChannel?
    @Published var showingConnectionStats = false
    @Published var showingPreferences = false
    @Published var preferencesTab: MumboPreferencesTab = .profile
    @Published var showingStreamsPanel = false
    @Published var showingAdminAuth = false
    @Published var showingAccountAuth = false
    @Published var showingBanList = false
    @Published var showingRegisteredUsers = false
    @Published var moderationTarget: ParticipantModerationTarget?
    @Published var participantPendingBioReset: MumboParticipant?
    @Published var showingLogoutConfirmation = false
    @Published var movePickerParticipant: MumboParticipant?
}

/// Pure, non-view workspace helpers shared by the decomposed child hosts and modifiers.
@MainActor
private enum MumboWorkspaceActions {
    static func rootChannelID(in store: MumboSessionStore) -> String {
        store.serverInfo?.rootChannelID ?? "root"
    }

    static func selectedChannel(in store: MumboSessionStore, selectedChannelID: String?) -> MumboChannel? {
        if let id = selectedChannelID, let match = store.channels.first(where: { $0.id == id }) {
            return match
        }
        if let activeID = store.activeChannelID, let match = store.channels.first(where: { $0.id == activeID }) {
            return match
        }
        let rootID = rootChannelID(in: store)
        return store.channels.first(where: { $0.id == rootID }) ?? store.channels.first
    }

    static func isPTTActive(in store: MumboSessionStore) -> Bool {
        store.transmitMode == .ptt && store.activeChannelID != nil
    }

    static func searchRevealAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.28, dampingFraction: 0.86)
    }

    static func handlePendingNotificationDestination(
        store: MumboSessionStore,
        selectedChannelID: Binding<String?>,
        activePage: Binding<MumboWorkspacePage>,
        directMessageTarget: Binding<MessagesView.DirectMessageTarget?>,
        compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    ) {
        guard store.isConnectedToServer,
              let destination = store.consumePendingNotificationDestination() else {
            return
        }
        switch destination {
        case let .channel(channelID):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            store.stopOutboundTyping()
            directMessageTarget.wrappedValue = nil
            store.setFocusedDirectPeer(nil)
            selectedChannelID.wrappedValue = channelID
            activePage.wrappedValue = .channels
            compactTab?.wrappedValue = MumboCompactTabRouter.tabForNotificationDestination(destination)
            store.setFocusedChannel(channelID)
            Task {
                await store.loadChannelHistory(channelID: channelID)
                await store.refreshChannelReadCursors(channelID: channelID)
            }
        case let .directMessage(peerIdentity, displayName):
            if selectedChannelID.wrappedValue == nil {
                selectedChannelID.wrappedValue = store.activeChannelID ?? store.channels.first?.id
            }
            activePage.wrappedValue = .channels
            openDirectMessage(
                store: store,
                identity: peerIdentity,
                displayName: displayName,
                directMessageTarget: directMessageTarget,
                compactTab: compactTab
            )
            compactTab?.wrappedValue = MumboCompactTabRouter.tabForNotificationDestination(destination)
        }
    }

    static func resolveDirectPeerDisplayName(
        store: MumboSessionStore,
        peerIdentity: String,
        fallback: String
    ) -> String {
        let trimmedID = peerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        if let participant = store.serverParticipants.first(where: { $0.identity == trimmedID }) {
            let candidate = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && !candidate.hasPrefix("usr_") {
                return candidate
            }
        }
        for participants in store.participantsByChannel.values {
            if let participant = participants.first(where: { $0.id == trimmedID }) {
                let candidate = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && !candidate.hasPrefix("usr_") {
                    return candidate
                }
            }
        }
        return MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
            peerIdentity: trimmedID,
            peerDisplayName: fallback
        )
    }

    static func openDirectMessage(
        store: MumboSessionStore,
        identity: String,
        displayName: String,
        directMessageTarget: Binding<MessagesView.DirectMessageTarget?>,
        compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    ) {
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID != store.effectiveLocalIdentity else { return }
        if directMessageTarget.wrappedValue?.identity != trimmedID {
            store.stopOutboundTyping()
        }
        let resolvedName = resolveDirectPeerDisplayName(
            store: store,
            peerIdentity: trimmedID,
            fallback: displayName
        )
        directMessageTarget.wrappedValue = MessagesView.DirectMessageTarget(
            identity: trimmedID,
            displayName: resolvedName
        )
        store.setFocusedDirectPeer(trimmedID)
        compactTab?.wrappedValue = MumboCompactTabRouter.tabForOpenDirectMessage()
        Task {
            await store.loadDirectMessages(peerIdentity: trimmedID)
            await store.refreshDirectReadCursor(peerIdentity: trimmedID)
        }
    }

    static func copyChannelLink(for channel: MumboChannel, in store: MumboSessionStore) {
        guard let baseURL = store.activeBookmark?.baseURLString else {
            store.showToast("Cannot copy link: no active server.", type: .error)
            return
        }
        do {
            let link = try MumboDeepLink.makeJoinURL(serverURL: baseURL, channelID: channel.id)
            copyToPasteboard(link.absoluteString)
            store.showToast("Copied link for #\(channel.name)", type: .success)
        } catch {
            store.showToast("Failed to copy channel link: \(error.localizedDescription)", type: .error)
        }
    }

    static func copyToPasteboard(_ text: String) {
        #if canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    static func canDelete(_ channel: MumboChannel, in store: MumboSessionStore) -> Bool {
        if channel.id == rootChannelID(in: store) { return false }
        if store.childCount(of: channel.id) > 0 { return false }
        if !(store.participantsByChannel[channel.id] ?? []).isEmpty { return false }
        return true
    }

    static func handleSearchEscape(
        store: MumboSessionStore,
        isSearchFocused: FocusState<Bool>.Binding,
        searchState: Binding<SidebarSearchState>,
        reduceMotion: Bool
    ) {
        if store.channelFilterText.isEmpty {
            isSearchFocused.wrappedValue = false
            withAnimation(searchRevealAnimation(reduceMotion: reduceMotion)) {
                searchState.wrappedValue.dismissIfEmpty()
            }
        } else {
            store.channelFilterText = ""
        }
    }

    static func dismissSidebarFocus(
        isSearchFocused: FocusState<Bool>.Binding,
        searchState: Binding<SidebarSearchState>,
        reduceMotion: Bool
    ) {
        SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: false,
            clearSearchFocus: {
                isSearchFocused.wrappedValue = false
                withAnimation(searchRevealAnimation(reduceMotion: reduceMotion)) {
                    searchState.wrappedValue.dismissIfEmpty()
                }
            }
        )
    }
}

private struct MumboWorkspaceStackHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    @ObservedObject var welcomeHubState: WelcomeHubState
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mumboUpdateService) private var updateService
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    let videoViewProvider: any LiveVideoViewProviding
    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState
    let columnVisibility: Binding<NavigationSplitViewVisibility>?
    let compactTab: Binding<MumboCompactWorkspaceTab>?
    let onSetCaptureGoLiveTab: ((GoLiveTab) -> Void)?

    private var isPTTActive: Bool {
        MumboWorkspaceActions.isPTTActive(in: store)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let updateService {
                MandatoryUpdateBannerHost(
                    updateService: updateService,
                    isVoiceActive: store.isVoiceActive,
                    onViewUpdate: {
                        NotificationCenter.default.post(name: .mumboPresentUpdateSheet, object: nil)
                    }
                )
            }

            ZStack(alignment: .top) {
                #if os(macOS)
                MumboMacPersistentSplitHost(
                    store: store,
                    preferences: preferences,
                    welcomeHubState: welcomeHubState,
                    searchPullCooldown: searchPullCooldown,
                    videoViewProvider: videoViewProvider,
                    selectedChannelID: $selectedChannelID,
                    activePage: $activePage,
                    directMessageTarget: $directMessageTarget,
                    searchState: $searchState,
                    isSearchFocused: isSearchFocused,
                    modals: modals
                )
                #else
                switch MumboAdaptiveWorkspaceLayout.root(
                    isConnected: store.isConnectedToServer,
                    isRegularWidth: horizontalSizeClass == .regular,
                    activePage: activePage
                ) {
                case .splitView:
                    if let columnVisibility {
                        MumboAdaptiveSplitHost(
                            store: store,
                            preferences: preferences,
                            rackManager: rackManager,
                            welcomeHubState: welcomeHubState,
                            searchPullCooldown: searchPullCooldown,
                            videoViewProvider: videoViewProvider,
                            selectedChannelID: $selectedChannelID,
                            activePage: $activePage,
                            directMessageTarget: $directMessageTarget,
                            searchState: $searchState,
                            isSearchFocused: isSearchFocused,
                            modals: modals,
                            columnVisibility: columnVisibility,
                            compactTab: compactTab
                        )
                    }
                case .compactConnected:
                    if let compactTab {
                        MumboCompactConnectedTabHost(
                            store: store,
                            preferences: preferences,
                            searchPullCooldown: searchPullCooldown,
                            videoViewProvider: videoViewProvider,
                            selectedChannelID: $selectedChannelID,
                            activePage: $activePage,
                            directMessageTarget: $directMessageTarget,
                            compactTab: compactTab,
                            searchState: $searchState,
                            isSearchFocused: isSearchFocused,
                            modals: modals
                        )
                    }
                case .audioMixer:
                    NavigationStack {
                        MumboAudioMixerPageHost(
                            store: store,
                            rackManager: rackManager,
                            activePage: $activePage,
                            compactTab: compactTab
                        )
                        .toolbar(.hidden, for: .navigationBar)
                    }
                case .compactWelcome:
                    WelcomeView(store: store, preferences: preferences, hubState: welcomeHubState)
                }
                #endif

                if store.isConnectedToServer && isPTTActive && preferences.showPTTButton {
                    PTTButton(isEnabled: true) { transmitting in
                        Task { await store.setPushToTalkTransmitting(transmitting) }
                    }
                }

                #if os(macOS)
                if store.isConnectedToServer && isPTTActive {
                    PTTKeyboardMonitor(
                        isEnabled: true,
                        binding: preferences.pttBinding
                    ) { transmitting in
                        Task { await store.setPushToTalkTransmitting(transmitting) }
                    }
                }
                #endif

                if let toast = store.toast {
                    ToastView(toast: toast) { action in
                        store.toast = nil
                        if action == .openAccountAuth {
                            modals.showingAccountAuth = true
                        }
                    }
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                    .zIndex(100)
                    .onTapGesture {
                        store.toast = nil
                    }
                }
            }
        }
        .animation(MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: store.toast?.id)
        .onAppear {
            store.bindPreferences(preferences)
        }
        #if os(iOS)
        .modifier(
            ConversationVisibilitySyncModifier(
                store: store,
                key: ConversationVisibilitySyncKey(
                    isConnected: store.isConnectedToServer,
                    isRegularWidth: horizontalSizeClass == .regular,
                    activePage: activePage,
                    compactTab: compactTab?.wrappedValue ?? .channels
                )
            )
        )
        #endif
        .modifier(
            NotificationDestinationModifier(
                destination: store.pendingNotificationDestination,
                isConnected: store.isConnectedToServer,
                onHandle: {
                    MumboWorkspaceActions.handlePendingNotificationDestination(
                        store: store,
                        selectedChannelID: $selectedChannelID,
                        activePage: $activePage,
                        directMessageTarget: $directMessageTarget,
                        compactTab: compactTab
                    )
                }
            )
        )
        #if os(macOS) && DEBUG
        .modifier(
            MumboUIReferenceCaptureHookModifier(
                onSetGoLiveTab: { tab in
                    onSetCaptureGoLiveTab?(tab)
                },
                onSelectChannel: { selectedChannelID = $0 }
            )
        )
        #endif
    }
}

private struct WorkspaceNotificationRoutingModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    #endif

    var isSearchFocused: FocusState<Bool>.Binding
    @Binding var searchState: SidebarSearchState
    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    let compactTab: Binding<MumboCompactWorkspaceTab>?
    let modals: WorkspaceModalState
    let onWindowReopened: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .modifier(
                WorkspaceSearchLifecycleModifier(
                    isConnected: store.isConnectedToServer,
                    isSearchFocused: isSearchFocused,
                    channelFilterText: store.channelFilterText,
                    animation: MumboWorkspaceActions.searchRevealAnimation(reduceMotion: reduceMotion),
                    searchState: $searchState,
                    onDisconnect: {
                        store.stopOutboundTyping()
                        directMessageTarget = nil
                        modals.movePickerParticipant = nil
                        activePage = .channels
                        compactTab?.wrappedValue = MumboCompactTabRouter.tabOnDisconnect()
                    }
                )
            )
            .onReceive(NotificationCenter.default.publisher(for: .mumboFocusMainWindow)) { _ in
                if selectedChannelID == nil, let activeID = store.activeChannelID {
                    selectedChannelID = activeID
                }
                onWindowReopened?()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenPreferences)) { notification in
                if let tab = notification.object as? MumboPreferencesTab {
                    modals.preferencesTab = tab
                }
                #if os(macOS)
                openSettings()
                #else
                modals.showingPreferences = true
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioSettings)) { _ in
                modals.preferencesTab = .audio
                #if os(macOS)
                openSettings()
                #else
                modals.showingPreferences = true
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioMixer)) { _ in
                #if os(macOS)
                openWindow(id: MumboWindowID.audioMixer)
                #else
                modals.showingPreferences = false
                activePage = .audioMixer
                onWindowReopened?()
                #endif
            }
            .modifier(
                MumboMenuBarActionModifier(
                    onOpenConnectionStats: {
                        guard store.isConnectedToServer else { return }
                        modals.showingConnectionStats = true
                    },
                    onOpenAdminAuth: {
                        guard store.isConnectedToServer else { return }
                        modals.showingAdminAuth = true
                    },
                    onOpenBanList: {
                        guard store.isConnectedToServer, store.isAdminAuthenticated else { return }
                        modals.showingBanList = true
                    },
                    onOpenRegisteredUsers: {
                        guard store.isConnectedToServer, store.isAdminAuthenticated else { return }
                        modals.showingRegisteredUsers = true
                    },
                    onCreateChannel: {
                        guard store.isConnectedToServer else { return }
                        let rootID = MumboWorkspaceActions.rootChannelID(in: store)
                        if let root = store.channels.first(where: { $0.id == rootID }) ?? store.channels.first {
                            modals.parentForNewChannel = root
                        }
                    },
                    onOpenGoLive: {
                        guard store.isVoiceActive else { return }
                        store.isGoLiveSheetPresented = true
                    }
                )
            )
    }
}

private struct WorkspacePrimarySheetsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    let selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    let modals: WorkspaceModalState
    let captureGoLiveInitialTab: GoLiveTab

    func body(content: Content) -> some View {
        content
            .modifier(
                WorkspaceSessionSheetsModifier(
                    store: store,
                    preferences: preferences,
                    rackManager: rackManager,
                    selectedChannelID: selectedChannelID,
                    activePage: $activePage,
                    modals: modals,
                    captureGoLiveInitialTab: captureGoLiveInitialTab
                )
            )
            .modifier(
                WorkspaceAdminSheetsModifier(
                    store: store,
                    modals: modals
                )
            )
    }
}

private struct WorkspaceSessionSheetsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    let selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @ObservedObject var modals: WorkspaceModalState
    let captureGoLiveInitialTab: GoLiveTab

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    @ViewBuilder
    private func makeGoLiveSheet(for channel: MumboChannel) -> some View {
        #if os(macOS) && DEBUG
        GoLiveSheetView(
            store: store,
            preferences: preferences,
            channel: channel,
            initialTab: captureGoLiveInitialTab
        )
        #else
        GoLiveSheetView(
            store: store,
            preferences: preferences,
            channel: channel
        )
        #endif
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $store.isGoLiveSheetPresented, onDismiss: {
                store.dismissGoLiveSheet()
            }) {
                if let channel = store.channels.first(where: { $0.id == store.activeChannelID }) ?? selectedChannel {
                    makeGoLiveSheet(for: channel)
                }
            }
            .sheet(isPresented: $modals.showingConnectionStats) {
                UserStatsView(store: store)
            }
            #if !os(macOS)
            .sheet(isPresented: $modals.showingPreferences) {
                PreferencesView(
                    store: store,
                    preferences: preferences,
                    rackManager: rackManager,
                    initialTab: modals.preferencesTab,
                    selectedTab: $modals.preferencesTab,
                    onOpenAudioMixer: {
                        modals.showingPreferences = false
                        activePage = .audioMixer
                    }
                )
            }
            #endif
            .sheet(isPresented: $modals.showingStreamsPanel) {
                if let channel = selectedChannel {
                    StreamPanelView(store: store, channel: channel)
                }
            }
            .sheet(isPresented: $modals.showingE2EESettings) {
                E2EESettingsSheet(store: store)
            }
    }
}

private struct WorkspaceAdminSheetsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var modals: WorkspaceModalState

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $modals.showingAdminAuth) {
                AdminAuthSheet(store: store)
            }
            .sheet(isPresented: $modals.showingAccountAuth) {
                AccountAuthSheet(store: store)
            }
            .sheet(isPresented: $modals.showingBanList) {
                BanListSheet(store: store)
            }
            .sheet(isPresented: $modals.showingRegisteredUsers) {
                RegisteredUsersSheet(store: store)
            }
            .sheet(item: $modals.moderationTarget) { target in
                ParticipantKickBanSheet(
                    target: target,
                    onKick: { participant, reason in
                        await store.moderateKickParticipant(participant, reason: reason)
                    },
                    onBan: { participant, reason, expiresAt, disconnectActive in
                        await store.moderateBanParticipant(
                            participant,
                            reason: reason,
                            expiresAt: expiresAt,
                            disconnectActive: disconnectActive
                        )
                    }
                )
            }
    }
}

private struct WorkspaceChannelModalsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @Binding var selectedChannelID: String?
    @ObservedObject var modals: WorkspaceModalState

    private var rootChannelID: String {
        MumboWorkspaceActions.rootChannelID(in: store)
    }

    private func makeChannelEditSheet(for channel: MumboChannel) -> some View {
        ChannelEditSheet(
            channel: channel,
            allChannels: store.channels,
            rootChannelID: rootChannelID,
            initialTab: modals.channelEditInitialTab,
            availableRoles: store.rbacRoles,
            canEditRoleACL: store.canManageChannelACL,
            availableMediaNodes: store.adminMediaNodes,
            canEditMediaNodes: store.isAdminAuthenticated,
            onLoadRoleOverrides: store.isAdminAuthenticated ? { channelID in
                if store.rbacRoles.isEmpty {
                    await store.refreshRoles()
                }
                return await store.fetchChannelRoleOverrides(channelID: channelID)
            } : nil,
            onSaveRoleOverrides: store.isAdminAuthenticated ? { channelID, draft in
                await store.saveChannelRoleOverrides(channelID: channelID, draft: draft)
            } : nil
        ) { id, request in
            await store.updateChannel(id: id, request: request)
        }
        .task {
            if store.isAdminAuthenticated && store.adminMediaNodes.isEmpty {
                await store.refreshMediaNodes()
            }
        }
    }

    private func makeChannelInfoSheet(for channel: MumboChannel) -> some View {
        ChannelInfoSheet(
            channel: channel,
            channelPath: MumboChannelNode.channelPath(for: channel.id, in: store.channels),
            participantCount: (store.participantsByChannel[channel.id] ?? []).count,
            isActive: store.activeChannelID == channel.id,
            isRoot: channel.id == rootChannelID,
            isPinned: store.isChannelPinned(channel.id),
            isHidden: store.isChannelHidden(channel.id),
            onJoin: {
                selectedChannelID = channel.id
                Task { await store.joinChannel(channel, isUserInitiated: true) }
            },
            onEdit: {
                modals.channelEditInitialTab = .general
                modals.channelToEdit = channel
            },
            onTogglePin: {
                store.togglePinChannel(channel.id)
            },
            onToggleHide: {
                store.toggleHideChannel(channel.id)
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: $modals.parentForNewChannel) { parent in
                ChannelEditSheet(parentChannel: parent) { parentID, name, description, position, maxUsers, temporary, password in
                    await store.createChannel(
                        parentID: parentID,
                        name: name,
                        description: description,
                        position: position,
                        maxUsers: maxUsers,
                        temporary: temporary,
                        password: password
                    )
                }
            }
            .sheet(item: $modals.channelToEdit) { channel in
                makeChannelEditSheet(for: channel)
            }
            .sheet(item: $modals.channelForInfo) { channel in
                makeChannelInfoSheet(for: channel)
            }
            .sheet(
                item: Binding(
                    get: { store.pendingPasswordPrompt },
                    set: { if $0 == nil { store.cancelPendingChannelPassword() } }
                )
            ) { prompt in
                ChannelPasswordPromptSheet(
                    prompt: prompt,
                    onSubmit: { password in
                        await store.submitPendingChannelPassword(password)
                    },
                    onCancel: {
                        store.cancelPendingChannelPassword()
                    }
                )
            }
            .sheet(
                item: Binding(
                    get: { store.pendingMovePasswordPrompt },
                    set: { if $0 == nil { store.cancelPendingMovePassword() } }
                )
            ) { prompt in
                ChannelPasswordPromptSheet(
                    prompt: prompt.asChannelPasswordPrompt,
                    onSubmit: { password in
                        await store.submitPendingMovePassword(password)
                    },
                    onCancel: {
                        store.cancelPendingMovePassword()
                    }
                )
            }
            .sheet(item: $modals.movePickerParticipant) { participant in
                MoveParticipantChannelPickerSheet(
                    participant: participant,
                    channels: store.channels,
                    rootChannelID: rootChannelID,
                    canMoveToChannel: { channel in
                        store.canMoveParticipant(
                            participant,
                            sourceChannelID: participant.channelID,
                            targetChannelID: channel.id
                        )
                    },
                    onSelectDestination: { targetChannel in
                        modals.movePickerParticipant = nil
                        Task {
                            await store.moveParticipant(participant, to: targetChannel)
                        }
                    }
                )
            }
    }
}

private struct WorkspaceConfirmationAlertsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var modals: WorkspaceModalState

    func body(content: Content) -> some View {
        content
            .alert(
                "Reset User Bio?",
                isPresented: Binding(
                    get: { modals.participantPendingBioReset != nil },
                    set: { if !$0 { modals.participantPendingBioReset = nil } }
                ),
                presenting: modals.participantPendingBioReset
            ) { participant in
                Button("Reset Bio", role: .destructive) {
                    let target = participant
                    modals.participantPendingBioReset = nil
                    Task {
                        await store.moderateResetUserBio(
                            userID: target.id,
                            displayName: target.displayName
                        )
                    }
                }
                Button("Cancel", role: .cancel) {
                    modals.participantPendingBioReset = nil
                }
            } message: { participant in
                Text("Clear \"\(participant.displayName)\"'s bio on the server? Your own bio will not be affected.")
            }
            .alert(
                "Switch Server?",
                isPresented: Binding(
                    get: { store.pendingServerSwitch != nil },
                    set: { if !$0 { store.cancelPendingDeepLinkSwitch() } }
                ),
                presenting: store.pendingServerSwitch
            ) { _ in
                Button("Switch Server") {
                    Task { await store.confirmPendingDeepLinkSwitch() }
                }
                Button("Cancel", role: .cancel) {
                    store.cancelPendingDeepLinkSwitch()
                }
            } message: { pending in
                if let channelTarget = pending.target.channelID ?? pending.target.channelPath {
                    Text("Disconnect from \(pending.currentServerURL) and connect to \(pending.target.canonicalServerURL) (channel: \(channelTarget))?")
                } else {
                    Text("Disconnect from \(pending.currentServerURL) and connect to \(pending.target.canonicalServerURL)?")
                }
            }
            .alert(
                "Log Out & Clear Credentials?",
                isPresented: $modals.showingLogoutConfirmation
            ) {
                Button("Log Out", role: .destructive) {
                    Task { await store.logoutAndClearCredentials() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This revokes your active refresh token on the server and removes all stored Keychain credentials for this server.")
            }
            .alert(
                "Delete Channel?",
                isPresented: Binding(
                    get: { modals.channelPendingDelete != nil },
                    set: { if !$0 { modals.channelPendingDelete = nil } }
                ),
                presenting: modals.channelPendingDelete
            ) { channel in
                Button("Delete", role: .destructive) {
                    modals.channelPendingDelete = nil
                    Task { await store.deleteChannel(id: channel.id) }
                }
                Button("Cancel", role: .cancel) {
                    modals.channelPendingDelete = nil
                }
            } message: { channel in
                Text("Delete \"\(channel.name)\" permanently? Its LiveKit room will also be removed.")
            }
    }
}

#if os(macOS)
/// Single persistent `NavigationSplitView` across connected and disconnected states so
/// logging out never destroys/recreates AppKit's `NSSplitViewController` or `NSToolbar`.
private struct MumboMacPersistentSplitHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var welcomeHubState: WelcomeHubState
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown

    let videoViewProvider: any LiveVideoViewProviding
    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if store.isConnectedToServer {
                    MumboConnectedSidebarHost(
                        store: store,
                        preferences: preferences,
                        searchPullCooldown: searchPullCooldown,
                        selectedChannelID: $selectedChannelID,
                        activePage: $activePage,
                        directMessageTarget: $directMessageTarget,
                        searchState: $searchState,
                        isSearchFocused: isSearchFocused,
                        modals: modals
                    )
                } else {
                    WelcomeSidebarContent(store: store, preferences: preferences, state: welcomeHubState)
                }
            }
            .navigationTitle("")
            .navigationSplitViewColumnWidth(min: 220, ideal: 292, max: 360)
        } detail: {
            Group {
                if store.isConnectedToServer {
                    MumboWorkspaceDetailHost(
                        store: store,
                        videoViewProvider: videoViewProvider,
                        selectedChannelID: selectedChannelID,
                        directMessageTarget: $directMessageTarget,
                        showingStreamsPanel: Binding(
                            get: { modals.showingStreamsPanel },
                            set: { modals.showingStreamsPanel = $0 }
                        ),
                        showingAccountAuth: Binding(
                            get: { modals.showingAccountAuth },
                            set: { modals.showingAccountAuth = $0 }
                        )
                    )
                } else {
                    WelcomeDetailContent(store: store, preferences: preferences, state: welcomeHubState)
                }
            }
            .navigationTitle("")
            .toolbar {
                if store.isConnectedToServer {
                    MumboMacDetailTitleToolbarItem(selectedChannel: selectedChannel)
                    MumboMacFlexibleToolbarSpacer()
                    MumboWorkspaceToolbarContent(
                        store: store,
                        activePage: $activePage,
                        modals: modals
                    )
                } else {
                    WelcomeDetailToolbarContent(state: welcomeHubState, store: store)
                }
            }
            .modifier(MacWindowToolbarBackgroundModifier())
        }
        .modifier(WelcomeModalsModifier(store: store, preferences: preferences, state: welcomeHubState))
    }
}

private struct MumboMacFlexibleToolbarSpacer: ToolbarContent {
    var body: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem(placement: .automatic) {
                Spacer()
            }
        }
        #else
        ToolbarItem(placement: .automatic) {
            Spacer()
        }
        #endif
    }
}

private struct MumboMacDetailTitleToolbarItem: ToolbarContent {
    let selectedChannel: MumboChannel?

    var body: some ToolbarContent {
        if let channel = selectedChannel {
            let titleContent = HStack(spacing: 4) {
                Image(systemName: "number")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(channel.name)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)

            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) {
                    titleContent
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) {
                    titleContent
                }
            }
        }
    }
}
#endif

private struct MumboConnectedSidebarHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState

    var body: some View {
        VStack(spacing: 0) {
            if searchState.shouldShowBar {
                MumboSidebarSearchBar(
                    store: store,
                    searchState: $searchState,
                    isSearchFocused: isSearchFocused
                )
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .top).combined(with: .opacity)
                )
            }
            if store.hiddenChannelCount > 0 || store.showHiddenChannels {
                MumboSidebarHiddenChannelsBar(
                    store: store,
                    searchState: $searchState,
                    isSearchFocused: isSearchFocused
                )
                Divider()
            }
            MumboConnectedChannelTreeHost(
                store: store,
                preferences: preferences,
                searchPullCooldown: searchPullCooldown,
                selectedChannelID: $selectedChannelID,
                activePage: $activePage,
                directMessageTarget: $directMessageTarget,
                compactTab: compactTab,
                searchState: $searchState,
                isSearchFocused: isSearchFocused,
                modals: modals
            )
            .onChange(of: store.sessionScopeGeneration) { _, _ in
                AttachmentPrefetchCache.shared.clearAll()
                MumboAttachmentDimensionCache.shared.clearAll()
                MumboPhotoStackPresentationCache.shared.clearAll()
                MumboImageCornerColorSampler.shared.clearAll()
                MumboRestrictedMessageBodyCache.shared.clearAll()
                Task { await MumboAvatarDecodeBatcher.shared.clearAll() }
            }
            Divider()
            MumboSidebarFooterHost(
                store: store,
                searchState: $searchState,
                isSearchFocused: isSearchFocused,
                showingAccountAuth: Binding(
                    get: { modals.showingAccountAuth },
                    set: { modals.showingAccountAuth = $0 }
                )
            )
        }
        .background {
            MumboSidebarBlankAreaDismissTarget(
                searchState: $searchState,
                isSearchFocused: isSearchFocused
            )
        }
    }
}

private struct MumboConnectedChannelTreeHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState

    private struct ChannelActions {
        let onSelectChannel: (MumboChannel) -> Void
        let onJoinChannel: (MumboChannel) -> Void
        let onCreateSubchannel: (MumboChannel) -> Void
        let onCopyChannelLink: (MumboChannel) -> Void
        let onEditChannel: (MumboChannel) -> Void
        let onOpenACL: (MumboChannel) -> Void
        let onOpenE2EE: (MumboChannel) -> Void
        let onShowChannelInfo: (MumboChannel) -> Void
        let onTogglePinChannel: (MumboChannel) -> Void
        let onToggleHideChannel: (MumboChannel) -> Void
        let onDeleteChannel: (MumboChannel) -> Void
        let canDeleteChannel: (MumboChannel) -> Bool
    }

    private struct ParticipantAudioAndMoveActions {
        let onSetParticipantVolume: (String, Double) -> Void
        let onSetParticipantLocalMuted: (String, Bool) -> Void
        let onResetParticipantAudio: (String) -> Void
        let onOpenAudioMixer: (MumboParticipant) -> Void
        let canMoveParticipant: (MumboParticipant, String, String?) -> Bool
        let onBeginMoveParticipant: (MumboParticipant) -> Void
        let onPresentMovePicker: (MumboParticipant) -> Void
        let onCancelMoveParticipant: () -> Void
        let onMoveParticipantToChannel: (MumboParticipant, MumboChannel) -> Void
    }

    private struct ModerationAndSocialActions {
        let onToggleServerMute: (MumboParticipant) -> Void
        let onToggleServerDeafen: (MumboParticipant) -> Void
        let onTogglePrioritySpeaker: (MumboParticipant) -> Void
        let onKickParticipant: (MumboParticipant) -> Void
        let onBanParticipant: (MumboParticipant) -> Void
        let onResetParticipantBio: (MumboParticipant) -> Void
        let onSetParticipantFriend: (String, Bool) -> Void
        let onSetParticipantIgnored: (String, Bool) -> Void
        let onSetParticipantNote: (String, String?) -> Void
        let onSendDirectMessage: (MumboParticipant) -> Void
        let onToggleIgnoreParticipant: (MumboParticipant) -> Void
        let isParticipantIgnored: (String) -> Bool
    }

    private struct DirectAndStreamActions {
        let onSelectDirectConversation: (MumboDirectConversation) -> Void
        let onStartNewDirectMessage: (MumboDirectMessageCandidate) -> Void
        let onExpandDirectMessagesSection: () -> Void
        let onGoLive: (MumboChannel) -> Void
        let onWatchLive: (MumboChannel) -> Void
        let onLoadUserProfile: (String) async throws -> MumboUserProfile
        let onLoadUserAvatar: (String, String?) async throws -> Data?
        let onResetUserBio: (String, String?, String) async throws -> MumboAdminResetUserBioResponse
        let onPullOffsetChanged: (CGFloat) -> Void
        let onBlankAreaTap: () -> Void
    }

    private func makeChannelActions() -> ChannelActions {
        ChannelActions(
            onSelectChannel: { channel in
                selectedChannelID = channel.id
                activePage = .channels
                if let compactTab {
                    compactTab.wrappedValue = MumboCompactTabRouter.tabForChannelSelection(currentTab: compactTab.wrappedValue)
                }
            },
            onJoinChannel: { channel in
                selectedChannelID = channel.id
                activePage = .channels
                if let compactTab {
                    compactTab.wrappedValue = MumboCompactTabRouter.tabForChannelSelection(currentTab: compactTab.wrappedValue)
                }
                Task { await store.joinChannel(channel, isUserInitiated: true) }
            },
            onCreateSubchannel: { parent in
                modals.parentForNewChannel = parent
            },
            onCopyChannelLink: { channel in
                MumboWorkspaceActions.copyChannelLink(for: channel, in: store)
            },
            onEditChannel: { channel in
                modals.channelEditInitialTab = .general
                modals.channelToEdit = channel
            },
            onOpenACL: { channel in
                modals.channelEditInitialTab = .roleACL
                modals.channelToEdit = channel
            },
            onOpenE2EE: { _ in
                modals.showingE2EESettings = true
            },
            onShowChannelInfo: { channel in
                modals.channelForInfo = channel
            },
            onTogglePinChannel: { channel in
                store.togglePinChannel(channel.id)
            },
            onToggleHideChannel: { channel in
                store.toggleHideChannel(channel.id)
            },
            onDeleteChannel: { channel in
                modals.channelPendingDelete = channel
            },
            canDeleteChannel: { channel in
                MumboWorkspaceActions.canDelete(channel, in: store)
            }
        )
    }

    private func makeParticipantAudioAndMoveActions() -> ParticipantAudioAndMoveActions {
        ParticipantAudioAndMoveActions(
            onSetParticipantVolume: { id, volume in
                Task { await store.setParticipantVolume(id: id, volume: volume) }
            },
            onSetParticipantLocalMuted: { id, muted in
                Task { await store.setParticipantLocalMuted(id: id, muted: muted) }
            },
            onResetParticipantAudio: { id in
                Task { await store.resetParticipantAudio(id: id) }
            },
            onOpenAudioMixer: { _ in
                #if os(macOS)
                openWindow(id: MumboWindowID.audioMixer)
                #else
                activePage = .audioMixer
                #endif
            },
            canMoveParticipant: { participant, sourceID, targetID in
                store.canMoveParticipant(
                    participant,
                    sourceChannelID: sourceID,
                    targetChannelID: targetID
                )
            },
            onBeginMoveParticipant: { participant in
                store.beginMoveParticipant(participant)
            },
            onPresentMovePicker: { participant in
                #if os(macOS)
                store.beginMoveParticipant(participant)
                #else
                modals.movePickerParticipant = participant
                #endif
            },
            onCancelMoveParticipant: {
                store.cancelMoveParticipant()
            },
            onMoveParticipantToChannel: { participant, targetChannel in
                if store.moveTargetParticipant?.id == participant.id {
                    Task { await store.confirmMoveParticipant(to: targetChannel) }
                } else {
                    Task { await store.moveParticipant(participant, to: targetChannel) }
                }
            }
        )
    }

    private func makeModerationAndSocialActions() -> ModerationAndSocialActions {
        ModerationAndSocialActions(
            onToggleServerMute: { participant in
                Task {
                    await store.moderateSetServerMuted(
                        participant,
                        muted: !participant.isServerMuted
                    )
                }
            },
            onToggleServerDeafen: { participant in
                Task {
                    await store.moderateSetServerDeafened(
                        participant,
                        deafened: !participant.isServerDeafened
                    )
                }
            },
            onTogglePrioritySpeaker: { participant in
                Task {
                    await store.moderateSetPrioritySpeaker(
                        participant,
                        enabled: !participant.isPrioritySpeaker
                    )
                }
            },
            onKickParticipant: { participant in
                modals.moderationTarget = ParticipantModerationTarget(
                    participant: participant,
                    action: .kick
                )
            },
            onBanParticipant: { participant in
                modals.moderationTarget = ParticipantModerationTarget(
                    participant: participant,
                    action: .ban
                )
            },
            onResetParticipantBio: { participant in
                modals.participantPendingBioReset = participant
            },
            onSetParticipantFriend: { id, isFriend in
                store.setParticipantFriend(id: id, isFriend: isFriend)
            },
            onSetParticipantIgnored: { id, isIgnored in
                Task { await store.setParticipantIgnored(id: id, isIgnored: isIgnored) }
            },
            onSetParticipantNote: { id, note in
                store.setParticipantNote(id: id, note: note)
            },
            onSendDirectMessage: { participant in
                MumboWorkspaceActions.openDirectMessage(
                    store: store,
                    identity: participant.id,
                    displayName: participant.displayName,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab
                )
            },
            onToggleIgnoreParticipant: { participant in
                let next = !store.isParticipantIgnored(participant.id)
                Task { await store.setParticipantIgnored(id: participant.id, isIgnored: next) }
            },
            isParticipantIgnored: { id in
                store.isParticipantIgnored(id)
            }
        )
    }

    private func makeDirectAndStreamActions() -> DirectAndStreamActions {
        DirectAndStreamActions(
            onSelectDirectConversation: { conversation in
                let resolved = MumboWorkspaceActions.resolveDirectPeerDisplayName(
                    store: store,
                    peerIdentity: conversation.peerIdentity,
                    fallback: conversation.resolvedDisplayName
                )
                MumboWorkspaceActions.openDirectMessage(
                    store: store,
                    identity: conversation.peerIdentity,
                    displayName: resolved,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab
                )
            },
            onStartNewDirectMessage: { candidate in
                MumboWorkspaceActions.openDirectMessage(
                    store: store,
                    identity: candidate.identity,
                    displayName: candidate.displayName,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab
                )
            },
            onExpandDirectMessagesSection: {
                Task { await store.refreshDirectConversations() }
            },
            onGoLive: { channel in
                selectedChannelID = channel.id
                store.isGoLiveSheetPresented = true
            },
            onWatchLive: { channel in
                if directMessageTarget != nil {
                    store.stopOutboundTyping()
                    directMessageTarget = nil
                }
                selectedChannelID = channel.id
                store.setFocusedChannel(channel.id)
                store.setFocusedDirectPeer(nil)
                compactTab?.wrappedValue = MumboCompactTabRouter.tabForWatchLive()
                guard store.activeChannelID == channel.id else {
                    Task { await store.joinChannel(channel, isUserInitiated: true) }
                    return
                }
                if let firstStream = store.activeLiveStreams(for: channel.id).first,
                   let trackSID = firstStream.trackSID {
                    Task { await store.watchLiveTrack(trackID: trackSID) }
                } else if let firstTrack = store.remoteVideoTracks.first {
                    Task { await store.watchLiveTrack(trackID: firstTrack.id) }
                }
            },
            onLoadUserProfile: { userID in
                try await store.fetchUserProfile(userID: userID)
            },
            onLoadUserAvatar: { userID, knownETag in
                try await store.loadUserAvatarData(userID: userID, knownETag: knownETag)
            },
            onResetUserBio: { userID, reason, adminToken in
                try await store.resetUserBioAsModerator(
                    userID: userID,
                    reason: reason,
                    adminBearerToken: adminToken
                )
            },
            onPullOffsetChanged: { offset in
                let wasShown = searchState.shouldShowBar
                var candidate = searchState
                candidate.handlePullOffset(offset)
                guard candidate.shouldShowBar != wasShown else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard SidebarSearchState.allowsTransition(
                    now: now,
                    lastTransition: searchPullCooldown.lastTransitionUptime
                ) else { return }
                searchPullCooldown.lastTransitionUptime = now
                withAnimation(MumboWorkspaceActions.searchRevealAnimation(reduceMotion: reduceMotion)) {
                    searchState = candidate
                }
                if !candidate.shouldShowBar {
                    isSearchFocused.wrappedValue = false
                }
            },
            onBlankAreaTap: {
                MumboWorkspaceActions.dismissSidebarFocus(
                    isSearchFocused: isSearchFocused,
                    searchState: $searchState,
                    reduceMotion: reduceMotion
                )
            }
        )
    }

    var body: some View {
        let sections = store.filteredOrderedChannelSections
        let channelActions = makeChannelActions()
        let audioMove = makeParticipantAudioAndMoveActions()
        let modSocial = makeModerationAndSocialActions()
        let dmStream = makeDirectAndStreamActions()
        let dmCandidates = MumboDirectMessageCandidate.buildList(
            presenceParticipants: store.serverParticipants,
            channelParticipants: store.participantsByChannel.values.flatMap { $0 },
            existingConversations: store.directConversations,
            localIdentity: store.effectiveLocalIdentity,
            ignoredIDs: store.ignoredParticipantIDs
        )
        let isActiveChannelE2EE: Bool = {
            if let activeID = store.activeChannelID,
               let channel = store.channels.first(where: { $0.id == activeID }),
               channel.isE2EEEnabled {
                return true
            }
            return store.e2eeStatus.enabled
        }()
        let audioMixContext = MumboChannelTreeAudioMixContext(
            status: store.downlinkAudioStatus,
            userPreferredMode: preferences.downlinkAudioMode,
            isConnectedToServer: store.serverInfo != nil,
            serverSupportsAudioMix: store.serverInfo?.supportsServerAudioMix ?? false,
            isE2EEChannel: isActiveChannelE2EE,
            manualSplitParticipantIDs: store.manualSplitParticipantIDs,
            enabledRemotePluginIdentities: store.enabledRemotePluginIdentities,
            onSetManualSplit: { id, split in
                store.setParticipantManualSplit(id: id, split: split)
            },
            onSwitchToServerMixed: {
                store.setDownlinkAudioMode(.mixed)
            }
        )
        ChannelTreeView(
            nodes: sections.tree,
            pinnedChannels: sections.pinned,
            pinnedChannelIDs: store.pinnedChannelIDs,
            hiddenChannelIDs: store.hiddenChannelIDs,
            activeChannelID: store.activeChannelID,
            selectedChannelID: selectedChannelID,
            channelSwitchStore: store.channelSwitchStore,
            rootChannelID: MumboWorkspaceActions.rootChannelID(in: store),
            participantsByChannel: store.structuralParticipantsByChannel,
            onSelectChannel: channelActions.onSelectChannel,
            onJoinChannel: channelActions.onJoinChannel,
            onCreateSubchannel: channelActions.onCreateSubchannel,
            onCopyChannelLink: channelActions.onCopyChannelLink,
            onEditChannel: channelActions.onEditChannel,
            onOpenACL: channelActions.onOpenACL,
            onOpenE2EE: channelActions.onOpenE2EE,
            canManageACL: store.canManageChannelACL,
            onShowChannelInfo: channelActions.onShowChannelInfo,
            onTogglePinChannel: channelActions.onTogglePinChannel,
            onToggleHideChannel: channelActions.onToggleHideChannel,
            onDeleteChannel: channelActions.onDeleteChannel,
            canDeleteChannel: channelActions.canDeleteChannel,
            onSetParticipantVolume: audioMove.onSetParticipantVolume,
            onSetParticipantLocalMuted: audioMove.onSetParticipantLocalMuted,
            onResetParticipantAudio: audioMove.onResetParticipantAudio,
            onOpenAudioMixer: audioMove.onOpenAudioMixer,
            canModerate: store.canModerateParticipants,
            canMoveParticipant: audioMove.canMoveParticipant,
            movingParticipant: store.moveTargetParticipant,
            onBeginMoveParticipant: audioMove.onBeginMoveParticipant,
            onPresentMovePicker: audioMove.onPresentMovePicker,
            onCancelMoveParticipant: audioMove.onCancelMoveParticipant,
            onMoveParticipantToChannel: audioMove.onMoveParticipantToChannel,
            onPullOffsetChanged: dmStream.onPullOffsetChanged,
            onToggleServerMute: modSocial.onToggleServerMute,
            onToggleServerDeafen: modSocial.onToggleServerDeafen,
            onTogglePrioritySpeaker: modSocial.onTogglePrioritySpeaker,
            onKickParticipant: modSocial.onKickParticipant,
            onBanParticipant: modSocial.onBanParticipant,
            onResetParticipantBio: modSocial.onResetParticipantBio,
            socialPreferences: store.participantSocialPreferences,
            onSetParticipantFriend: modSocial.onSetParticipantFriend,
            onSetParticipantIgnored: modSocial.onSetParticipantIgnored,
            onSetParticipantNote: modSocial.onSetParticipantNote,
            unreadCountsByChannel: store.unreadCountsByChannel,
            unreadMentionCountsByChannel: store.unreadMentionCountsByChannel,
            directConversations: store.directConversations,
            onlineParticipantIDs: Set(store.serverParticipants.map(\.identity)),
            directMessageCandidates: dmCandidates,
            selectedDirectPeerIdentity: directMessageTarget?.identity,
            onSelectDirectConversation: dmStream.onSelectDirectConversation,
            onStartNewDirectMessage: dmStream.onStartNewDirectMessage,
            onExpandDirectMessagesSection: dmStream.onExpandDirectMessagesSection,
            liveStreamCountByChannel: store.liveStreamCountByChannel,
            onGoLive: dmStream.onGoLive,
            onWatchLive: dmStream.onWatchLive,
            onSendDirectMessage: modSocial.onSendDirectMessage,
            onToggleIgnoreParticipant: modSocial.onToggleIgnoreParticipant,
            isParticipantIgnored: modSocial.isParticipantIgnored,
            isPriorityDuckingEnabled: preferences.prioritySpeakerDuckingEnabled,
            audioTelemetry: store.audioTelemetry,
            avatarServerKey: store.currentServerKey ?? "",
            avatarIdentity: store.effectiveLocalIdentity ?? "",
            sessionScopeGeneration: store.sessionScopeGeneration,
            userProfilesByID: store.userProfilesByID,
            avatarVersionsByID: store.avatarVersionsByID,
            onLoadUserProfile: dmStream.onLoadUserProfile,
            onLoadUserAvatar: dmStream.onLoadUserAvatar,
            onResetUserBio: dmStream.onResetUserBio,
            onBlankAreaTap: dmStream.onBlankAreaTap,
            audioMixContext: audioMixContext
        )
    }
}

#if !os(macOS)
private struct ConversationVisibilitySyncKey: Equatable {
    let isConnected: Bool
    let isRegularWidth: Bool
    let activePage: MumboWorkspacePage
    let compactTab: MumboCompactWorkspaceTab
}

private struct ConversationVisibilitySyncModifier: ViewModifier {
    let store: MumboSessionStore
    let key: ConversationVisibilitySyncKey

    private var isVisible: Bool {
        MumboCompactTabRouter.isConversationSurfaceVisible(
            isRegularWidth: key.isRegularWidth,
            isConnected: key.isConnected,
            activePage: key.activePage,
            compactTab: key.compactTab
        )
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                store.setConversationSurfaceVisible(isVisible)
            }
            .onChange(of: key) { _, _ in
                store.setConversationSurfaceVisible(isVisible)
            }
    }
}

/// Native compact-width iOS two-tab connected workspace (`Channels` and `Messages`).
/// Extracted as a concrete `View` struct to stay well under the iOS main-thread stack budget.
private struct MumboCompactConnectedTabHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let videoViewProvider: any LiveVideoViewProviding
    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    @Binding var compactTab: MumboCompactWorkspaceTab
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    private var messagesNavigationTitle: String {
        if let target = directMessageTarget {
            return MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
                peerIdentity: target.identity,
                peerDisplayName: target.displayName
            )
        }
        return selectedChannel.map { "# \($0.name)" } ?? ""
    }

    private var isConversationVisible: Bool {
        MumboCompactTabRouter.isConversationSurfaceVisible(
            isRegularWidth: false,
            isConnected: store.isConnectedToServer,
            activePage: activePage,
            compactTab: compactTab
        )
    }

    var body: some View {
        TabView(selection: $compactTab) {
            NavigationStack {
                MumboConnectedSidebarHost(
                    store: store,
                    preferences: preferences,
                    searchPullCooldown: searchPullCooldown,
                    selectedChannelID: $selectedChannelID,
                    activePage: $activePage,
                    directMessageTarget: $directMessageTarget,
                    compactTab: $compactTab,
                    searchState: $searchState,
                    isSearchFocused: isSearchFocused,
                    modals: modals
                )
                .navigationTitle(store.serverInfo?.name ?? "Mumbo")
                .navigationBarTitleDisplayMode(.automatic)
                .toolbar {
                    MumboWorkspaceToolbarContent(
                        store: store,
                        activePage: $activePage,
                        modals: modals
                    )
                }
            }
            .tag(MumboCompactWorkspaceTab.channels)
            .tabItem {
                Label(String(localized: "Channels"), systemImage: "person.3.fill")
            }

            NavigationStack {
                MumboWorkspaceDetailHost(
                    store: store,
                    videoViewProvider: videoViewProvider,
                    selectedChannelID: selectedChannelID,
                    directMessageTarget: $directMessageTarget,
                    compactTab: $compactTab,
                    isConversationVisible: isConversationVisible,
                    showingStreamsPanel: Binding(
                        get: { modals.showingStreamsPanel },
                        set: { modals.showingStreamsPanel = $0 }
                    ),
                    showingAccountAuth: Binding(
                        get: { modals.showingAccountAuth },
                        set: { modals.showingAccountAuth = $0 }
                    )
                )
                .navigationTitle(messagesNavigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    MumboWorkspaceToolbarContent(
                        store: store,
                        activePage: $activePage,
                        modals: modals
                    )
                }
            }
            .tag(MumboCompactWorkspaceTab.messages)
            .tabItem {
                Label(String(localized: "Messages"), systemImage: "bubble.left.fill")
            }
            .badge(MumboCompactTabRouter.messagesBadgeText(for: store.totalUnreadCount))
        }
        .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: store.totalUnreadCount)
        .animation(MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion), value: store.isVoiceActive)
        .onAppear {
            store.setConversationSurfaceVisible(isConversationVisible)
        }
        .onChange(of: isConversationVisible) { _, visible in
            store.setConversationSurfaceVisible(visible)
        }
    }
}

/// Split view shared by iPad regular width. Stays mounted after logout and only swaps its
/// column contents, so columns never collapse or jump.
private struct MumboAdaptiveSplitHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    @ObservedObject var welcomeHubState: WelcomeHubState
    @ObservedObject var searchPullCooldown: SidebarSearchPullCooldown
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let videoViewProvider: any LiveVideoViewProviding
    @Binding var selectedChannelID: String?
    @Binding var activePage: MumboWorkspacePage
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    let modals: WorkspaceModalState
    @Binding var columnVisibility: NavigationSplitViewVisibility
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            Group {
                if store.isConnectedToServer {
                    MumboConnectedSidebarHost(
                        store: store,
                        preferences: preferences,
                        searchPullCooldown: searchPullCooldown,
                        selectedChannelID: $selectedChannelID,
                        activePage: $activePage,
                        directMessageTarget: $directMessageTarget,
                        compactTab: compactTab,
                        searchState: $searchState,
                        isSearchFocused: isSearchFocused,
                        modals: modals
                    )
                } else {
                    WelcomeSidebarContent(store: store, preferences: preferences, state: welcomeHubState)
                }
            }
            .navigationTitle(store.isConnectedToServer ? (store.serverInfo?.name ?? "Mumbo") : "")
            .navigationBarTitleDisplayMode(store.isConnectedToServer ? .automatic : .inline)
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)
            .toolbar {
                if store.isConnectedToServer,
                   MumboMacToolbarLayout.hostColumn(isRegularWidth: isRegularWidth) == .sidebar {
                    MumboWorkspaceToolbarContent(
                        store: store,
                        activePage: $activePage,
                        modals: modals
                    )
                }
            }
            .animation(MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion), value: store.isVoiceActive)
        } detail: {
            Group {
                switch MumboAdaptiveWorkspaceLayout.detail(
                    isConnected: store.isConnectedToServer,
                    activePage: activePage
                ) {
                case .audioMixer:
                    MumboAudioMixerPageHost(
                        store: store,
                        rackManager: rackManager,
                        activePage: $activePage,
                        compactTab: compactTab
                    )
                    .navigationTitle("")
                case .conversation:
                    MumboWorkspaceDetailHost(
                        store: store,
                        videoViewProvider: videoViewProvider,
                        selectedChannelID: selectedChannelID,
                        directMessageTarget: $directMessageTarget,
                        compactTab: compactTab,
                        isConversationVisible: activePage == .channels,
                        showingStreamsPanel: Binding(
                            get: { modals.showingStreamsPanel },
                            set: { modals.showingStreamsPanel = $0 }
                        ),
                        showingAccountAuth: Binding(
                            get: { modals.showingAccountAuth },
                            set: { modals.showingAccountAuth = $0 }
                        )
                    )
                    .navigationTitle(selectedChannel.map { "# \($0.name)" } ?? "")
                case .welcome:
                    WelcomeDetailContent(store: store, preferences: preferences, state: welcomeHubState)
                        .navigationTitle("")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                let toolbarMode = MumboAdaptiveWorkspaceLayout.detailToolbar(
                    isConnected: store.isConnectedToServer,
                    isRegularWidth: isRegularWidth,
                    activePage: activePage
                )
                if toolbarMode == .welcome {
                    WelcomeDetailToolbarContent(state: welcomeHubState, store: store)
                } else if toolbarMode == .audioControls {
                    MumboWorkspaceToolbarContent(
                        store: store,
                        activePage: $activePage,
                        modals: modals
                    )
                }
            }
            .animation(MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion), value: store.isVoiceActive)
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(WelcomeModalsModifier(store: store, preferences: preferences, state: welcomeHubState))
        .onAppear {
            welcomeHubState.seedInitialSectionIfNeeded(hasBookmarks: !store.bookmarks.isEmpty)
        }
    }
}
#endif

private struct MumboAudioMixerPageHost: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var rackManager: AudioPluginRackManager
    @Binding var activePage: MumboWorkspacePage
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil

    var body: some View {
        AudioPluginMixerView(
            rackManager: rackManager,
            store: store,
            backTitle: store.isConnectedToServer ? "Channels" : "Back",
            onBack: {
                activePage = .channels
                if store.isConnectedToServer {
                    compactTab?.wrappedValue = MumboCompactTabRouter.tabOnAudioMixerBack()
                }
            }
        )
    }
}

private enum ToolbarAudioControl {
    case deafen
    case mute
}

private struct ToolbarAudioControlPresentation {
    let symbolName: String
    let semanticTint: Color?
    let foregroundColor: Color
    let title: String
    let tooltip: String
    let isLocked: Bool

    @MainActor
    static func resolve(
        control: ToolbarAudioControl,
        store: MumboSessionStore
    ) -> ToolbarAudioControlPresentation {
        switch control {
        case .deafen:
            let isLocked = store.isServerDeafened
            let title: String = if store.isServerDeafened {
                "Deafened by server moderator"
            } else {
                store.isDeafened ? "Undeafen" : "Deafen"
            }
            let tooltip = isLocked
                ? "Deafened by server moderator — cannot undeafen locally"
                : title
            let semanticTint: Color? = store.isServerDeafened
                ? Color.blue
                : (store.isDeafened ? Color.red : nil)
            let symbolName = (store.isDeafened || store.isServerDeafened)
                ? "speaker.slash.fill"
                : "speaker.wave.2.fill"
            return ToolbarAudioControlPresentation(
                symbolName: symbolName,
                semanticTint: semanticTint,
                foregroundColor: semanticTint ?? Color.primary,
                title: title,
                tooltip: tooltip,
                isLocked: isLocked
            )
        case .mute:
            let isLocked = store.isServerMuted || store.isServerDeafened
            let title: String = if store.isServerDeafened {
                "Muted and deafened by server moderator"
            } else if store.isServerMuted {
                "Muted by server moderator"
            } else {
                store.isMuted ? "Unmute" : "Mute"
            }
            let tooltip = isLocked
                ? "Muted by server moderator — cannot unmute locally"
                : title
            let semanticTint: Color? = (store.isServerMuted || store.isServerDeafened)
                ? Color.blue
                : (store.isDeafened
                    ? Color.red
                    : (store.isMuted ? Color.orange : nil))
            let symbolName = (store.isMuted || store.isServerMuted || store.isServerDeafened)
                ? "mic.slash.fill"
                : "mic.fill"
            return ToolbarAudioControlPresentation(
                symbolName: symbolName,
                semanticTint: semanticTint,
                foregroundColor: semanticTint ?? Color.primary,
                title: title,
                tooltip: tooltip,
                isLocked: isLocked
            )
        }
    }
}

#if os(macOS)
/// Concentric `[Deafen | Mute | Leave]` row for the macOS titlebar toolbar (`36 pt`).
private struct MumboAudioControlsRow: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            audioButton(control: .deafen)
            audioButton(control: .mute)

            if store.isVoiceActive {
                Button(role: .destructive) {
                    InteractionFeedback.action()
                    Task { await store.leaveChannel() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.red)
                }
                .buttonStyle(MacToolbarCompactIconButtonStyle())
                .transition(MumboMotionTokens.toolbarControlTransition(reduceMotion: reduceMotion))
                .help("Leave Voice Channel")
                .accessibilityLabel("Leave Voice Channel")
            }
        }
        .animation(MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion), value: store.isVoiceActive)
        .frame(height: MumboMacToolbarLayout.pillHeight)
    }

    private func audioButton(control: ToolbarAudioControl) -> some View {
        let presentation = ToolbarAudioControlPresentation.resolve(control: control, store: store)
        return Button {
            InteractionFeedback.action()
            Task {
                switch control {
                case .deafen: await store.toggleDeafen()
                case .mute: await store.toggleMute()
                }
            }
        } label: {
            Image(systemName: presentation.symbolName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(presentation.foregroundColor)
                .contentTransition(.symbolEffect(.replace))
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.symbolName)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.title)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.isLocked)
        }
        .buttonStyle(MacToolbarCompactIconButtonStyle())
        .disabled(presentation.isLocked)
        .accessibilityLabel(presentation.title)
        .help(presentation.tooltip)
    }
}
#else
/// iOS / iPadOS 17–25 fallback `[Deafen | Mute | Leave]` pill meeting Apple HIG's `44 pt` target.
private struct MumboIOSFallbackAudioControlsRow: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            audioButton(control: .deafen)
            audioButton(control: .mute)

            if store.isVoiceActive {
                Button(role: .destructive) {
                    InteractionFeedback.action()
                    Task { await store.leaveChannel() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.red)
                }
                .buttonStyle(IOSToolbarCompactIconButtonStyle())
                .transition(MumboMotionTokens.toolbarControlTransition(reduceMotion: reduceMotion))
                .help("Leave Voice Channel")
                .accessibilityLabel("Leave Voice Channel")
            }
        }
        .animation(MumboMotionTokens.floatingControlAppear(reduceMotion: reduceMotion), value: store.isVoiceActive)
        .frame(height: MumboIOSToolbarLayout.pillHeight)
    }

    private func audioButton(control: ToolbarAudioControl) -> some View {
        let presentation = ToolbarAudioControlPresentation.resolve(control: control, store: store)
        return Button {
            InteractionFeedback.action()
            Task {
                switch control {
                case .deafen: await store.toggleDeafen()
                case .mute: await store.toggleMute()
                }
            }
        } label: {
            Image(systemName: presentation.symbolName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(presentation.foregroundColor)
                .contentTransition(.symbolEffect(.replace))
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.symbolName)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.title)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.isLocked)
        }
        .buttonStyle(IOSToolbarCompactIconButtonStyle())
        .disabled(presentation.isLocked)
        .accessibilityLabel(presentation.title)
        .help(presentation.tooltip)
    }
}
#endif

private struct MumboWorkspaceToolbarContent: ToolbarContent {
    @ObservedObject var store: MumboSessionStore
    @Binding var activePage: MumboWorkspacePage
    let modals: WorkspaceModalState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    private func openAudioMixer() {
        #if os(macOS)
        openWindow(id: MumboWindowID.audioMixer)
        #else
        activePage = .audioMixer
        #endif
    }

    #if !os(macOS)
    private func iosNativeAudioButton(control: ToolbarAudioControl) -> some View {
        let presentation = ToolbarAudioControlPresentation.resolve(control: control, store: store)
        return Button {
            InteractionFeedback.action()
            Task {
                switch control {
                case .deafen: await store.toggleDeafen()
                case .mute: await store.toggleMute()
                }
            }
        } label: {
            Image(systemName: presentation.symbolName)
                .foregroundStyle(presentation.foregroundColor)
                .contentTransition(.symbolEffect(.replace))
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.symbolName)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.title)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: presentation.isLocked)
        }
        .tint(presentation.semanticTint)
        .disabled(presentation.isLocked)
        .accessibilityLabel(presentation.title)
        .help(presentation.tooltip)
    }

    private var iosNativeLeaveButton: some View {
        Button(role: .destructive) {
            InteractionFeedback.action()
            Task { await store.leaveChannel() }
        } label: {
            Image(systemName: "phone.down.fill")
                .foregroundStyle(.red)
        }
        .tint(.red)
        .transition(MumboMotionTokens.toolbarControlTransition(reduceMotion: reduceMotion))
        .help("Leave Voice Channel")
        .accessibilityLabel("Leave Voice Channel")
    }
    #endif

    var body: some ToolbarContent {
        #if os(macOS)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                MumboAudioControlsRow(store: store)
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                MumboAudioControlsRow(store: store)
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            MumboAudioControlsRow(store: store)
        }
        #endif
        #else
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            ToolbarItemGroup(placement: .primaryAction) {
                iosNativeAudioButton(control: .deafen)
                iosNativeAudioButton(control: .mute)
                if store.isVoiceActive {
                    iosNativeLeaveButton
                }
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                MumboCompactToolbarMoreMenu(
                    store: store,
                    modals: modals,
                    onOpenAudioMixer: openAudioMixer
                )
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                MumboIOSFallbackAudioControlsRow(store: store)
                    .modifier(ToolbarPillMaterialModifier())
            }
            ToolbarItem(placement: .primaryAction) {
                MumboCompactToolbarMoreMenu(
                    store: store,
                    modals: modals,
                    onOpenAudioMixer: openAudioMixer
                )
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            MumboIOSFallbackAudioControlsRow(store: store)
                .modifier(ToolbarPillMaterialModifier())
        }
        ToolbarItem(placement: .primaryAction) {
            MumboCompactToolbarMoreMenu(
                store: store,
                modals: modals,
                onOpenAudioMixer: openAudioMixer
            )
        }
        #endif
        #endif
    }
}

#if !os(macOS)
private struct MumboCompactToolbarMoreMenu: View {
    @ObservedObject var store: MumboSessionStore
    let modals: WorkspaceModalState
    let onOpenAudioMixer: () -> Void

    var body: some View {
        Menu {
            if store.isVoiceActive {
                Button {
                    InteractionFeedback.action()
                    store.isGoLiveSheetPresented = true
                } label: {
                    Label("Go Live…", systemImage: "dot.radiowaves.left.and.right")
                }
                Divider()
            }

            Button {
                InteractionFeedback.action()
                onOpenAudioMixer()
            } label: {
                Label("Audio Plugin Mixer", systemImage: "waveform.path.ecg")
            }

            Button {
                InteractionFeedback.action()
                modals.showingPreferences = true
            } label: {
                Label("Preferences", systemImage: "gearshape")
            }

            Divider()

            Button {
                modals.showingConnectionStats = true
            } label: {
                Label("Connection Stats & Server Info", systemImage: "chart.bar.xaxis")
            }

            Menu {
                Button {
                    modals.showingAdminAuth = true
                } label: {
                    Label(
                        store.isAdminAuthenticated
                            ? "Operator Session (\(store.adminRole?.displayName ?? "Active"))"
                            : (store.serverInfo?.isAdminAPIExplicitlyUnavailable == true
                                ? "Operator Sign In (Unavailable)…"
                                : "Operator Sign In…"),
                        systemImage: store.isAdminAuthenticated
                            ? "person.badge.shield.checkmark"
                            : (store.serverInfo?.isAdminAPIExplicitlyUnavailable == true
                                ? "exclamationmark.shield"
                                : "key.fill")
                    )
                }
                if store.isAdminAuthenticated {
                    Divider()
                    Button {
                        modals.showingBanList = true
                    } label: {
                        Label("Ban List…", systemImage: "hand.raised.slash")
                    }
                    Button {
                        modals.showingRegisteredUsers = true
                    } label: {
                        Label("Registered Users…", systemImage: "person.2.badge.gearshape")
                    }
                }
            } label: {
                Label(
                    "Moderation Console",
                    systemImage: store.isAdminAuthenticated ? "shield.lefthalf.filled" : "shield"
                )
            }

            Divider()

            Button {
                store.toggleShowHiddenChannels()
            } label: {
                Label(
                    store.showHiddenChannels ? "Hide Hidden Channels" : "Show Hidden Channels",
                    systemImage: store.showHiddenChannels ? "eye" : "eye.slash"
                )
            }

            Button {
                let rootID = MumboWorkspaceActions.rootChannelID(in: store)
                if let root = store.channels.first(where: { $0.id == rootID }) ?? store.channels.first {
                    modals.parentForNewChannel = root
                }
            } label: {
                Label("Create Channel", systemImage: "plus")
            }

            Button {
                Task { await store.refreshChannelsAndPresence() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }

            Divider()

            Button(role: .destructive) {
                Task { await store.disconnectFromServer() }
            } label: {
                Label("Disconnect from Server", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .help("More Actions")
        .accessibilityLabel("More")
    }
}
#endif

private struct MumboSidebarSearchBar: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter channels or users", text: $store.channelFilterText)
                .textFieldStyle(.plain)
                .focused(isSearchFocused)
                .accessibilityLabel("Filter channels or users")
                #if os(macOS)
                .onExitCommand {
                    MumboWorkspaceActions.handleSearchEscape(
                        store: store,
                        isSearchFocused: isSearchFocused,
                        searchState: $searchState,
                        reduceMotion: reduceMotion
                    )
                }
                #else
                .onKeyPress(.escape) {
                    MumboWorkspaceActions.handleSearchEscape(
                        store: store,
                        isSearchFocused: isSearchFocused,
                        searchState: $searchState,
                        reduceMotion: reduceMotion
                    )
                    return .handled
                }
                #endif
            if !store.channelFilterText.isEmpty {
                Button {
                    store.channelFilterText = ""
                    if !isSearchFocused.wrappedValue {
                        withAnimation(MumboWorkspaceActions.searchRevealAnimation(reduceMotion: reduceMotion)) {
                            searchState.dismissIfEmpty()
                        }
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .modifier(SidebarSearchCapsuleModifier())
        .contentShape(Capsule())
        .onTapGesture {
            isSearchFocused.wrappedValue = true
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

private struct MumboSidebarHiddenChannelsBar: View {
    @ObservedObject var store: MumboSessionStore
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: store.showHiddenChannels ? "eye" : "eye.slash")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(
                store.showHiddenChannels
                    ? "Showing \(store.hiddenChannelCount) hidden channel\(store.hiddenChannelCount == 1 ? "" : "s")"
                    : "\(store.hiddenChannelCount) hidden channel\(store.hiddenChannelCount == 1 ? "" : "s")"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            Spacer()
            Toggle(
                "Show Hidden Channels",
                isOn: Binding(
                    get: { store.showHiddenChannels },
                    set: { store.setShowHiddenChannels($0) }
                )
            )
            .labelsHidden()
            .controlSize(.mini)
            .accessibilityLabel("Show Hidden Channels")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background {
            MumboSidebarBlankAreaDismissTarget(
                searchState: $searchState,
                isSearchFocused: isSearchFocused
            )
        }
    }
}

private struct MumboSidebarBlankAreaDismissTarget: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding

    var body: some View {
        #if os(macOS)
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                MumboWorkspaceActions.dismissSidebarFocus(
                    isSearchFocused: isSearchFocused,
                    searchState: $searchState,
                    reduceMotion: reduceMotion
                )
            }
        #else
        Color.clear
        #endif
    }
}

private struct MumboSidebarFooterHost: View {
    @ObservedObject var store: MumboSessionStore
    @Binding var searchState: SidebarSearchState
    var isSearchFocused: FocusState<Bool>.Binding
    @Binding var showingAccountAuth: Bool

    var body: some View {
        let showSignIn = MumboSidebarFooterPolicy.showsSignInButton(
            isConnectedToServer: store.isConnectedToServer,
            isSignedInToServerAccount: store.isSignedInToServerAccount,
            isCredentialStoreLocked: store.isCredentialStoreLocked
        )
        let showLeaveServer = MumboSidebarFooterPolicy.showsLeaveServerButton(
            isConnectedToServer: store.isConnectedToServer
        )
        VStack(spacing: 6) {
            if let identity = store.resolvedIdentity {
                HStack(spacing: 6) {
                    Image(systemName: store.isCredentialStoreLocked ? "lock.fill" : (identity.isGuest ? "person.crop.circle" : "checkmark.shield.fill"))
                        .font(.caption2)
                        .foregroundStyle(store.isCredentialStoreLocked ? Color.orange : (identity.isGuest ? Color.secondary : Color.accentColor))
                    Text("\(identity.identityTypeLabel) · \(identity.preferredDisplayLabel)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !identity.roles.isEmpty {
                        Text(identity.roles.joined(separator: ","))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if showSignIn {
                        Button("Sign In") {
                            showingAccountAuth = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .accessibilityLabel("Sign In")
                    }
                    if showLeaveServer {
                        leaveServerFooterButton
                    }
                }
            } else if store.isConnectedToServer {
                HStack(spacing: 6) {
                    Text(store.isCredentialStoreLocked ? "Keychain locked" : "Guest")
                        .font(.caption2)
                        .foregroundStyle(store.isCredentialStoreLocked ? Color.orange : Color.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if showSignIn {
                        Button("Sign In") {
                            showingAccountAuth = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .accessibilityLabel("Sign In")
                    }
                    if showLeaveServer {
                        leaveServerFooterButton
                    }
                }
            }
            if let activeChannel = store.activeChannel() {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Text("#\(activeChannel.name)")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    LiveSidebarLatencyBadge(
                        latencyStore: store.latencyStore,
                        activeBookmarkID: store.activeBookmark?.id
                    )
                }
            } else {
                HStack {
                    Text("Not in a voice channel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    LiveSidebarLatencyBadge(
                        latencyStore: store.latencyStore,
                        activeBookmarkID: store.activeBookmark?.id
                    )
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            MumboSidebarBlankAreaDismissTarget(
                searchState: $searchState,
                isSearchFocused: isSearchFocused
            )
        }
        .background(.ultraThinMaterial)
    }

    private var leaveServerFooterButton: some View {
        Button {
            InteractionFeedback.action()
            Task { await store.disconnectFromServer() }
        } label: {
            Image(systemName: "rectangle.portrait.and.arrow.right")
                .font(.caption2)
        }
        .buttonStyle(.borderless)
        .controlSize(.mini)
        .help("Disconnect from Server")
        .accessibilityLabel("Leave Server")
    }
}

private struct MumboWorkspaceDetailHost: View {
    private struct DetailBannerAnimationState: Equatable {
        let isCredentialStoreLocked: Bool
        let isLoopbackActive: Bool
        let isRecording: Bool
        let showsLiveStage: Bool
    }

    @ObservedObject var store: MumboSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let videoViewProvider: any LiveVideoViewProviding
    let selectedChannelID: String?
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    var isConversationVisible: Bool = true
    @Binding var showingStreamsPanel: Bool
    @Binding var showingAccountAuth: Bool

    private var selectedChannel: MumboChannel? {
        MumboWorkspaceActions.selectedChannel(in: store, selectedChannelID: selectedChannelID)
    }

    var body: some View {
        let channel = selectedChannel
        let isJoined = channel.map { store.activeChannelID == $0.id } ?? false
        let channelLiveStreams = channel.map { store.activeLiveStreams(for: $0.id) } ?? []
        let splitError: String? = isJoined ? store.splitStreamError : nil
        let showsLiveStage = channel != nil && (
            !channelLiveStreams.isEmpty || (isJoined && !store.remoteVideoTracks.isEmpty) || (splitError != nil)
        )
        let bannerAnimationState = DetailBannerAnimationState(
            isCredentialStoreLocked: store.isCredentialStoreLocked,
            isLoopbackActive: store.loopbackMode.isActive,
            isRecording: store.isRecording,
            showsLiveStage: showsLiveStage
        )

        VStack(spacing: 0) {
            if store.isCredentialStoreLocked {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.orange)
                    Text("Secure storage is locked — reconnect paused to preserve your identity.")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14))
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }
            if store.loopbackMode.isActive {
                LiveLoopbackBannerContainer(
                    mode: store.loopbackMode,
                    isOutputMuted: store.isLoopbackOutputMuted,
                    audioTelemetry: store.audioTelemetry,
                    onStop: {
                        Task { await store.stopLoopback() }
                    }
                )
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }
            if store.isRecording {
                MumboRecordingBannerView()
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }
            if let channel {
                LiveChannelSwitchHeaderOverlay(
                    switchStore: store.channelSwitchStore,
                    onRetry: {
                        if let targetID = store.channelSwitchStore.transition.targetChannelID,
                           let target = store.channels.first(where: { $0.id == targetID }) {
                            Task { await store.joinChannel(target, isUserInitiated: true) }
                        }
                    },
                    onDismiss: {
                        store.dismissChannelSwitchFailure()
                    }
                )
                if showsLiveStage {
                    MumboDetailLiveStageHost(
                        store: store,
                        channel: channel,
                        isJoined: isJoined,
                        channelLiveStreams: channelLiveStreams,
                        splitError: splitError,
                        videoViewProvider: videoViewProvider
                    )
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                }
                MumboDetailMessagesHost(
                    store: store,
                    channel: channel,
                    isJoined: isJoined,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab,
                    isConversationVisible: isConversationVisible,
                    showingStreamsPanel: $showingStreamsPanel,
                    showingAccountAuth: $showingAccountAuth
                )
                .task(id: channel.id) {
                    store.setFocusedChannel(channel.id)
                    await store.loadChannelHistory(channelID: channel.id)
                    await store.refreshChannelReadCursors(channelID: channel.id)
                }
                .task(id: directMessageTarget?.identity) {
                    if let peer = directMessageTarget?.identity {
                        await store.refreshDirectReadCursor(peerIdentity: peer)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Select a Channel",
                    systemImage: "bubble.left.and.text.bubble.right",
                    description: Text("Select a channel in the sidebar, or double-click to join its LiveKit voice room.")
                )
            }
        }
        .animation(MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: bannerAnimationState)
        .background(Color.secondarySystemBackground)
        .mumboScrollEdgeEffect(edges: .top, style: .soft, hasContent: true)
    }
}

private struct MumboDetailLiveStageHost: View {
    @ObservedObject var store: MumboSessionStore
    let channel: MumboChannel
    let isJoined: Bool
    let channelLiveStreams: [LiveStream]
    let splitError: String?
    let videoViewProvider: any LiveVideoViewProviding

    var body: some View {
        let splitBadgeLabel: String? = (isJoined ? store.splitStreamState.badgeLabel : nil)
            ?? store.channelLiveMetaByChannel[channel.id]?.splitBadgeLabel
        LiveStageView(
            channelName: channel.name,
            liveStreams: channelLiveStreams,
            remoteVideoTracks: isJoined ? store.remoteVideoTracks : [],
            watchedTrackIDs: store.activeWatchedTrackIDs,
            focusedTrackID: store.focusedStageTrackID,
            layoutMode: store.stageLayoutMode,
            maxConcurrentStreams: store.channelLiveMetaByChannel[channel.id]?.maxConcurrentStreams ?? 2,
            streamVolumes: store.streamAudioVolumes,
            mutedTrackIDs: store.streamAudioMutedIDs,
            videoViewProvider: videoViewProvider,
            qosSnapshotProvider: { trackID in
                store.videoQoSSnapshot(for: trackID)
            },
            canGoLive: isJoined && (store.channelMediaACL.allowScreenShare || !channel.isE2EEEnabled),
            splitNodeBadgeLabel: splitBadgeLabel,
            splitStreamErrorMessage: splitError,
            onWatchTrack: { trackID in
                Task { await store.watchLiveTrack(trackID: trackID) }
            },
            onStopWatchingTrack: { trackID in
                Task { await store.stopWatchingLiveTrack(trackID: trackID) }
            },
            onFocusTrack: { trackID in
                store.focusStageTrack(trackID: trackID)
            },
            onSetStreamVolume: { trackID, volume in
                Task { await store.setStreamAudioVolume(trackID: trackID, volume: volume) }
            },
            onToggleStreamMute: { trackID in
                Task { await store.toggleStreamAudioMute(trackID: trackID) }
            },
            onChangeLayoutMode: { mode in
                store.setStageLayoutMode(mode)
            },
            onOpenGoLive: {
                store.isGoLiveSheetPresented = true
            },
            onRetrySplitStream: {
                Task { await store.retrySplitStreamConnection() }
            }
        )
    }
}

private struct MumboDetailMessagesHost: View {
    @ObservedObject var store: MumboSessionStore
    let channel: MumboChannel
    let isJoined: Bool
    @Binding var directMessageTarget: MessagesView.DirectMessageTarget?
    var compactTab: Binding<MumboCompactWorkspaceTab>? = nil
    var isConversationVisible: Bool = true
    @Binding var showingStreamsPanel: Bool
    @Binding var showingAccountAuth: Bool

    private struct ProfileAndStageCallbacks {
        let onLoadUserProfile: (String) async throws -> MumboUserProfile
        let onStartDirectMessageFromProfile: (MumboParticipant) -> Void
        let onResetUserBio: (String, String?, String) async throws -> MumboAdminResetUserBioResponse
        let onOpenGoLive: () -> Void
        let onToggleScreenShare: () -> Void
        let onOpenWHIP: () -> Void
        let onToggleCamera: () -> Void
        let onOpenStreamsPanel: () -> Void
    }

    private struct ConversationAndSendCallbacks {
        let onMarkConversationRead: (String, UInt64?) -> Void
        let onBottomLockChanged: (Bool) -> Void
        let onComposerTypingChanged: (Bool) -> Void
        let onClearDirectMessageTarget: () -> Void
        let onLoadMoreHistory: () async -> Void
        let onSendMessage: (String) async -> Bool
        let onSendMessageWithAttachments: (String, [String]) async -> Bool
        let onSendMessageWithMentions: (String, [String], [String], Bool) async -> Bool
        let onSendDirectMessage: (MessagesView.DirectMessageTarget, String, [String]) async -> Bool
        let onSendDirectMessageWithMentions: (MessagesView.DirectMessageTarget, String, [String], [String]) async -> Bool
        let onStartDirectMessage: (MessagesView.DirectMessageTarget) -> Void
        let onRetryMessage: (MumboChatMessage) async -> Bool
    }

    private struct AttachmentAndActionCallbacks {
        let onUploadImage: (Data, String, String, String?) async throws -> MumboAttachment
        let onUploadImageHDR: (Data, String, String, String?, Bool) async throws -> MumboAttachment
        let onUploadLivePhotoVideo: (String, Data, String) async throws -> MumboAttachment
        let onLoadAttachmentData: (String, MumboAttachmentVariant) async throws -> Data
        let onLoadLivePhotoVideo: (String) async throws -> Data
        let onLoadUserAvatar: (String, String?) async throws -> Data?
        let onCleanupGalleryPreviews: () -> Void
        let onEditMessage: (MumboChatMessage, String, [String], Bool) async -> Bool
        let onDeleteMessage: (MumboChatMessage) async -> Bool
        let onToggleReaction: (MumboChatMessage, String) async -> Bool
        let onSendMessageWithReply: (String, [String], [String], Bool, String?) async -> Bool
        let onSendDirectMessageWithReply: (MessagesView.DirectMessageTarget, String, [String], [String], String?) async -> Bool
        let onOpenAccountAuth: () -> Void
    }

    private func makeProfileAndStageCallbacks() -> ProfileAndStageCallbacks {
        ProfileAndStageCallbacks(
            onLoadUserProfile: { userID in
                try await store.fetchUserProfile(userID: userID)
            },
            onStartDirectMessageFromProfile: { participant in
                MumboWorkspaceActions.openDirectMessage(
                    store: store,
                    identity: participant.id,
                    displayName: participant.displayName,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab
                )
            },
            onResetUserBio: { userID, reason, adminToken in
                try await store.resetUserBioAsModerator(
                    userID: userID,
                    reason: reason,
                    adminBearerToken: adminToken
                )
            },
            onOpenGoLive: {
                store.isGoLiveSheetPresented = true
            },
            onToggleScreenShare: {
                Task { await store.toggleScreenShare() }
            },
            onOpenWHIP: {
                store.isGoLiveSheetPresented = true
            },
            onToggleCamera: {
                Task { await store.toggleCamera() }
            },
            onOpenStreamsPanel: {
                showingStreamsPanel = true
            }
        )
    }

    private func makeConversationAndSendCallbacks() -> ConversationAndSendCallbacks {
        ConversationAndSendCallbacks(
            onMarkConversationRead: { messageID, seq in
                if let pmTarget = directMessageTarget {
                    store.scheduleMarkDirectRead(
                        peerIdentity: pmTarget.identity,
                        messageID: messageID,
                        seq: seq
                    )
                } else {
                    store.scheduleMarkChannelRead(
                        channelID: channel.id,
                        messageID: messageID,
                        seq: seq
                    )
                }
            },
            onBottomLockChanged: { isLocked in
                store.setFocusedConversationPinnedToBottom(isLocked)
            },
            onComposerTypingChanged: { isTyping in
                if let pmTarget = directMessageTarget {
                    store.reportDirectComposerTyping(
                        peerIdentity: pmTarget.identity,
                        isTyping: isTyping
                    )
                } else {
                    store.reportChannelComposerTyping(
                        channelID: channel.id,
                        isTyping: isTyping
                    )
                }
            },
            onClearDirectMessageTarget: {
                store.stopOutboundTyping()
                directMessageTarget = nil
                store.setFocusedDirectPeer(nil)
            },
            onLoadMoreHistory: {
                await store.loadChannelHistory(channelID: channel.id, loadMore: true)
            },
            onSendMessage: { text in
                await store.sendChatMessage(text, channelID: channel.id)
            },
            onSendMessageWithAttachments: { text, attachmentIDs in
                await store.sendChatMessage(text, channelID: channel.id, attachmentIDs: attachmentIDs)
            },
            onSendMessageWithMentions: { text, attachmentIDs, mentionIdentities, mentionAll in
                await store.sendChatMessage(
                    text,
                    channelID: channel.id,
                    attachmentIDs: attachmentIDs,
                    mentionIdentities: mentionIdentities,
                    mentionAll: mentionAll
                )
            },
            onSendDirectMessage: { target, text, attachmentIDs in
                await store.sendDirectMessage(
                    to: target.identity,
                    displayName: target.displayName,
                    body: text,
                    attachmentIDs: attachmentIDs
                )
            },
            onSendDirectMessageWithMentions: { target, text, attachmentIDs, mentionIdentities in
                await store.sendDirectMessage(
                    to: target.identity,
                    displayName: target.displayName,
                    body: text,
                    attachmentIDs: attachmentIDs,
                    mentionIdentities: mentionIdentities
                )
            },
            onStartDirectMessage: { target in
                MumboWorkspaceActions.openDirectMessage(
                    store: store,
                    identity: target.identity,
                    displayName: target.displayName,
                    directMessageTarget: $directMessageTarget,
                    compactTab: compactTab
                )
            },
            onRetryMessage: { failedMessage in
                if failedMessage.kind == .directMessage, let peer = failedMessage.recipientID {
                    return await store.retryDirectMessage(clientMsgID: failedMessage.clientMsgID, peerIdentity: peer)
                }
                return await store.retryChatMessage(clientMsgID: failedMessage.clientMsgID, in: failedMessage.channelID)
            }
        )
    }

    private func makeAttachmentAndActionCallbacks() -> AttachmentAndActionCallbacks {
        AttachmentAndActionCallbacks(
            onUploadImage: { data, mimeType, filename, recipientIdentity in
                try await store.uploadImageAttachment(
                    data: data,
                    mimeType: mimeType,
                    filename: filename,
                    channelID: recipientIdentity == nil ? channel.id : nil,
                    recipientIdentity: recipientIdentity
                )
            },
            onUploadImageHDR: { data, mimeType, filename, recipientIdentity, isHDR in
                try await store.uploadImageAttachment(
                    data: data,
                    mimeType: mimeType,
                    filename: filename,
                    channelID: recipientIdentity == nil ? channel.id : nil,
                    recipientIdentity: recipientIdentity,
                    isHDR: isHDR
                )
            },
            onUploadLivePhotoVideo: { attachmentID, data, mimeType in
                try await store.uploadLivePhotoVideo(
                    attachmentID: attachmentID,
                    data: data,
                    mimeType: mimeType,
                    channelID: directMessageTarget == nil ? channel.id : nil,
                    recipientIdentity: directMessageTarget?.identity
                )
            },
            onLoadAttachmentData: { id, variant in
                try await store.loadAttachmentData(id: id, variant: variant)
            },
            onLoadLivePhotoVideo: { id in
                try await store.loadAttachmentData(id: id, variant: .liveVideo)
            },
            onLoadUserAvatar: { userID, knownETag in
                try await store.loadUserAvatarData(userID: userID, knownETag: knownETag)
            },
            onCleanupGalleryPreviews: {
                store.cleanupAttachmentPreviews()
            },
            onEditMessage: { message, newBody, mentionIdentities, mentionAll in
                guard let messageID = message.serverMessageID else { return false }
                if message.kind == .directMessage, let pmTarget = directMessageTarget {
                    return await store.editDirectMessage(
                        peerIdentity: pmTarget.identity,
                        messageID: messageID,
                        body: newBody,
                        format: message.format,
                        mentionIdentities: mentionIdentities
                    )
                }
                return await store.editChannelMessage(
                    messageID: messageID,
                    channelID: message.channelID,
                    body: newBody,
                    format: message.format,
                    mentionIdentities: mentionIdentities,
                    mentionAll: mentionAll
                )
            },
            onDeleteMessage: { message in
                guard let messageID = message.serverMessageID else { return false }
                if message.kind == .directMessage, let pmTarget = directMessageTarget {
                    return await store.deleteDirectMessage(
                        peerIdentity: pmTarget.identity,
                        messageID: messageID
                    )
                }
                return await store.deleteChannelMessage(
                    messageID: messageID,
                    channelID: message.channelID
                )
            },
            onToggleReaction: { message, emoji in
                guard let messageID = message.serverMessageID else { return false }
                if message.kind == .directMessage, let pmTarget = directMessageTarget {
                    return await store.toggleDirectReaction(
                        peerIdentity: pmTarget.identity,
                        messageID: messageID,
                        emoji: emoji
                    )
                }
                return await store.toggleChannelReaction(
                    messageID: messageID,
                    channelID: message.channelID,
                    emoji: emoji
                )
            },
            onSendMessageWithReply: { text, attachmentIDs, mentionIdentities, mentionAll, replyToID in
                await store.sendChatMessage(
                    text,
                    channelID: channel.id,
                    attachmentIDs: attachmentIDs,
                    mentionIdentities: mentionIdentities,
                    mentionAll: mentionAll,
                    replyToID: replyToID
                )
            },
            onSendDirectMessageWithReply: { target, text, attachmentIDs, mentionIdentities, replyToID in
                await store.sendDirectMessage(
                    to: target.identity,
                    displayName: target.displayName,
                    body: text,
                    attachmentIDs: attachmentIDs,
                    mentionIdentities: mentionIdentities,
                    replyToID: replyToID
                )
            },
            onOpenAccountAuth: {
                showingAccountAuth = true
            }
        )
    }

    var body: some View {
        let canShareScreen = isJoined && store.channelMediaACL.allowScreenShare
        let canUseCamera = isJoined && store.channelMediaACL.allowVideo
        let streamCount = store.byteStreams(for: channel.id).count + store.byteTransferProgress.count
        let isLiveActive = store.isScreenShareEnabled || store.activeWhipSession != nil
        let profileStage = makeProfileAndStageCallbacks()
        let conversationSend = makeConversationAndSendCallbacks()
        let mediaActions = makeAttachmentAndActionCallbacks()
        let messages = directMessageTarget.map { store.directMessages(for: $0.identity) }
            ?? store.timelineMessages(for: channel.id)
        let typingItems = directMessageTarget.map {
            store.typingParticipants(forDirectPeer: $0.identity)
        } ?? store.typingParticipants(forChannel: channel.id)
        let mentionCandidates = store.mentionCandidates(
            for: channel.id,
            isDirectMessage: directMessageTarget != nil,
            allDisplayName: MumboMentionUIStyle.localizedAllTokenLabel
        )
        MessagesView(
            channel: channel,
            messages: messages,
            isJoined: isJoined,
            localIdentity: store.effectiveLocalIdentity,
            socialPreferences: store.participantSocialPreferences,
            hasMoreHistory: store.chatHistoryHasMoreByChannel[channel.id] ?? false,
            isLoadingHistory: store.isLoadingChatHistoryByChannel.contains(channel.id),
            attachmentsByID: store.attachmentsByID,
            directMessageTarget: directMessageTarget,
            typingParticipantItems: typingItems,
            channelReadCursors: store.channelReadCursors(for: channel.id),
            directPeerReceipt: directMessageTarget.flatMap { store.directPeerReceipt(for: $0.identity) },
            channelParticipants: store.participantsByChannel[channel.id] ?? [],
            presenceParticipants: store.serverParticipants,
            mentionCandidates: mentionCandidates,
            avatarServerKey: store.currentServerKey ?? "",
            avatarIdentity: store.effectiveLocalIdentity ?? "",
            sessionScopeGeneration: store.sessionScopeGeneration,
            avatarVersionsByID: store.avatarVersionsByID,
            prefetchCache: AttachmentPrefetchCache.shared,
            participants: store.participantsByChannel.values.flatMap { $0 },
            userProfilesByID: store.userProfilesByID,
            canShareScreen: canShareScreen,
            canUseCamera: canUseCamera,
            isScreenShareEnabled: store.isScreenShareEnabled,
            isCameraEnabled: store.isCameraEnabled,
            isLiveActive: isLiveActive,
            streamCount: streamCount,
            onLoadUserProfile: profileStage.onLoadUserProfile,
            onStartDirectMessageFromProfile: profileStage.onStartDirectMessageFromProfile,
            onResetUserBio: profileStage.onResetUserBio,
            onOpenGoLive: profileStage.onOpenGoLive,
            onToggleScreenShare: profileStage.onToggleScreenShare,
            onOpenWHIP: profileStage.onOpenWHIP,
            onToggleCamera: profileStage.onToggleCamera,
            onOpenStreamsPanel: profileStage.onOpenStreamsPanel,
            isWindowActive: store.isApplicationActive && isConversationVisible,
            onMarkConversationRead: conversationSend.onMarkConversationRead,
            onBottomLockChanged: conversationSend.onBottomLockChanged,
            onComposerTypingChanged: conversationSend.onComposerTypingChanged,
            onClearDirectMessageTarget: conversationSend.onClearDirectMessageTarget,
            onLoadMoreHistory: conversationSend.onLoadMoreHistory,
            onSendMessage: conversationSend.onSendMessage,
            onSendMessageWithAttachments: conversationSend.onSendMessageWithAttachments,
            onSendMessageWithMentions: conversationSend.onSendMessageWithMentions,
            onSendDirectMessage: conversationSend.onSendDirectMessage,
            onSendDirectMessageWithMentions: conversationSend.onSendDirectMessageWithMentions,
            onStartDirectMessage: conversationSend.onStartDirectMessage,
            onRetryMessage: conversationSend.onRetryMessage,
            onUploadImage: mediaActions.onUploadImage,
            onUploadImageHDR: mediaActions.onUploadImageHDR,
            onUploadLivePhotoVideo: mediaActions.onUploadLivePhotoVideo,
            onLoadAttachmentData: mediaActions.onLoadAttachmentData,
            onLoadLivePhotoVideo: mediaActions.onLoadLivePhotoVideo,
            isVoiceCallActive: store.isVoiceActive,
            isAudioOutputMuted: store.isLoopbackOutputMuted,
            isChannelE2EE: directMessageTarget == nil && store.isChannelE2EEEnabled(channelID: channel.id),
            retentionPolicy: store.serverInfo?.retentionPolicy,
            onLoadUserAvatar: mediaActions.onLoadUserAvatar,
            onCleanupGalleryPreviews: mediaActions.onCleanupGalleryPreviews,
            canManageMessages: channel.myPermissions?.manageMessages ?? false,
            onEditMessage: mediaActions.onEditMessage,
            onDeleteMessage: mediaActions.onDeleteMessage,
            onToggleReaction: mediaActions.onToggleReaction,
            onSendMessageWithReply: mediaActions.onSendMessageWithReply,
            onSendDirectMessageWithReply: mediaActions.onSendDirectMessageWithReply,
            guestDirectMessagesAllowed: store.serverInfo?.guestDirectMessages,
            isSignedInAccount: store.isSignedInToServerAccount,
            onOpenAccountAuth: mediaActions.onOpenAccountAuth
        )
    }
}

public struct MumboRecordingBannerView: View {
    public init() {}

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "record.circle.fill")
                .foregroundStyle(.white)
            Text("Recording in progress — this room is being recorded by the server.")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.red.opacity(0.92))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Recording active. This room is being recorded by the server.")
    }
}

public struct MumboConnectionBadge: View {
    public let connectionState: VoiceConnectionState
    public let channelDisplayName: String?

    public init(connectionState: VoiceConnectionState, channelDisplayName: String? = nil) {
        self.connectionState = connectionState
        self.channelDisplayName = channelDisplayName
    }

    public var body: some View {
        let displayTarget: String? = {
            guard let name = channelDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                return nil
            }
            return name
        }()
        switch connectionState {
        case .disconnected:
            Label("Not in voice", systemImage: "bolt.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .connecting(roomName):
            Label("Connecting to \(displayTarget ?? roomName)…", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption)
                .foregroundStyle(.orange)
        case let .connected(roomName):
            Label("Connected: \(displayTarget ?? roomName)", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

private struct NotificationDestinationModifier: ViewModifier {
    let destination: MumboNotificationDestination?
    let isConnected: Bool
    let onHandle: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                onHandle()
            }
            .onChange(of: destination) { _, _ in
                onHandle()
            }
            .onChange(of: isConnected) { _, connected in
                if connected {
                    onHandle()
                }
            }
    }
}

private struct MumboMenuBarActionModifier: ViewModifier {
    let onOpenConnectionStats: () -> Void
    let onOpenAdminAuth: () -> Void
    let onOpenBanList: () -> Void
    let onOpenRegisteredUsers: () -> Void
    let onCreateChannel: () -> Void
    let onOpenGoLive: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenConnectionStats)) { _ in
                onOpenConnectionStats()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAdminAuth)) { _ in
                onOpenAdminAuth()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenBanList)) { _ in
                onOpenBanList()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenRegisteredUsers)) { _ in
                onOpenRegisteredUsers()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboCreateChannel)) { _ in
                onCreateChannel()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboOpenGoLive)) { _ in
                onOpenGoLive()
            }
    }
}

public extension Notification.Name {
    static let mumboOpenGoLive = Notification.Name("com.mumbo.openGoLive")
}

#if os(macOS) && DEBUG
private struct MumboUIReferenceCaptureHookModifier: ViewModifier {
    let onSetGoLiveTab: (GoLiveTab) -> Void
    let onSelectChannel: (String) -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferenceSetGoLiveTab)) { notification in
                guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1",
                      let raw = notification.object as? String,
                      let tab = GoLiveTab(rawValue: raw) else {
                    return
                }
                onSetGoLiveTab(tab)
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferenceSelectChannel)) { notification in
                guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1",
                      let channelID = notification.object as? String else {
                    return
                }
                onSelectChannel(channelID)
            }
    }
}
#endif

/// Shared formatting and accessibility metadata for the single canonical sidebar RTT badge.
enum SidebarLatencyPresentation {
    static let accessibilityIdentifier = "sidebar-server-rtt"
    static let helpText = "Server round-trip latency"

    static func displayText(latencyMs: Int?) -> String? {
        guard let latencyMs else { return nil }
        return "\(latencyMs) ms"
    }

    static func accessibilityLabel(latencyMs: Int?) -> String? {
        guard let latencyMs else { return nil }
        return "Server latency \(latencyMs) ms"
    }
}

private struct WorkspaceSearchLifecycleModifier: ViewModifier {
    let isConnected: Bool
    var isSearchFocused: FocusState<Bool>.Binding
    let channelFilterText: String
    let animation: Animation
    @Binding var searchState: SidebarSearchState
    let onDisconnect: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: isConnected) { _, connected in
                if !connected {
                    searchState.clearAndDismiss()
                    isSearchFocused.wrappedValue = false
                    onDisconnect()
                }
            }
            .onChange(of: isSearchFocused.wrappedValue) { _, focused in
                withAnimation(animation) {
                    searchState.handleFocusChanged(focused)
                }
            }
            .onChange(of: channelFilterText) { _, newValue in
                withAnimation(animation) {
                    searchState.handleQueryChanged(newValue)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mumboFocusSidebarSearch)) { _ in
                guard isConnected else { return }
                withAnimation(animation) {
                    searchState.handleKeyboardFocusInvoke()
                }
                DispatchQueue.main.async {
                    isSearchFocused.wrappedValue = true
                }
            }
    }
}

@MainActor
private final class SidebarSearchPullCooldown: ObservableObject {
    var lastTransitionUptime: TimeInterval = 0
}

private struct MacWindowToolbarBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            content.toolbarBackgroundVisibility(.automatic, for: .windowToolbar)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct SidebarSearchCapsuleModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(Color.systemGray5, in: Capsule())
        }
        #else
        content
            .background(Color.systemGray5, in: Capsule())
        #endif
    }
}

private struct MacToolbarCompactIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .frame(width: MumboMacToolbarLayout.buttonSlotWidth, height: MumboMacToolbarLayout.pillHeight)
                .background(
                    Circle()
                        .fill(
                            configuration.isPressed
                                ? Color.primary.opacity(0.14)
                                : (isHovered && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .padding(3)
                )
                .scaleEffect(
                    MumboMotionTokens.pressScale(
                        isPressed: configuration.isPressed,
                        reduceMotion: reduceMotion
                    )
                )
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(MumboMotionTokens.interactivePress(reduceMotion: reduceMotion), value: configuration.isPressed)
                .animation(MumboMotionTokens.interactivePress(reduceMotion: reduceMotion), value: isHovered)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: isEnabled)
                #if os(macOS)
                .contentShape(Circle())
                #else
                .contentShape(Rectangle())
                #endif
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

#if !os(macOS)
/// iOS / iPadOS 17–25 compact toolbar button style honoring Apple HIG's `44 pt` target.
private struct IOSToolbarCompactIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IOSButtonBody(configuration: configuration)
    }

    private struct IOSButtonBody: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .frame(width: MumboIOSToolbarLayout.buttonSlotWidth, height: MumboIOSToolbarLayout.pillHeight)
                .background(
                    Circle()
                        .fill(
                            configuration.isPressed
                                ? Color.primary.opacity(0.14)
                                : (isHovered && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .padding(3)
                )
                .scaleEffect(
                    MumboMotionTokens.pressScale(
                        isPressed: configuration.isPressed,
                        reduceMotion: reduceMotion
                    )
                )
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(MumboMotionTokens.interactivePress(reduceMotion: reduceMotion), value: configuration.isPressed)
                .animation(MumboMotionTokens.interactivePress(reduceMotion: reduceMotion), value: isHovered)
                .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: isEnabled)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

/// iOS 17–25 fallback for the toolbar pill; iOS 26+ uses native Liquid Glass.
private struct ToolbarPillMaterialModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}
#endif

/// Searchable hierarchical destination picker sheet for moving a participant to another channel.
public struct MoveParticipantChannelPickerSheet: View {
    public let participant: MumboParticipant
    public let channels: [MumboChannel]
    public let rootChannelID: String
    public let canMoveToChannel: (MumboChannel) -> Bool
    public let onSelectDestination: (MumboChannel) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    public init(
        participant: MumboParticipant,
        channels: [MumboChannel],
        rootChannelID: String = "root",
        canMoveToChannel: @escaping (MumboChannel) -> Bool,
        onSelectDestination: @escaping (MumboChannel) -> Void
    ) {
        self.participant = participant
        self.channels = channels
        self.rootChannelID = rootChannelID
        self.canMoveToChannel = canMoveToChannel
        self.onSelectDestination = onSelectDestination
    }

    private var flattenedNodes: [(channel: MumboChannel, depth: Int)] {
        let tree = MumboChannelNode.buildTree(from: channels)
        var result: [(channel: MumboChannel, depth: Int)] = []
        func walk(_ nodes: [MumboChannelNode], depth: Int) {
            for node in nodes {
                result.append((channel: node.channel, depth: depth))
                walk(node.children, depth: depth + 1)
            }
        }
        walk(tree, depth: 0)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return result }
        return result.filter { $0.channel.name.localizedCaseInsensitiveContains(trimmed) }
    }

    public var body: some View {
        NavigationStack {
            List {
                ForEach(flattenedNodes, id: \.channel.id) { entry in
                    let channel = entry.channel
                    let isCurrent = (channel.id == participant.channelID)
                    let isAllowed = !isCurrent && canMoveToChannel(channel)
                    Button {
                        onSelectDestination(channel)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                                .frame(width: CGFloat(entry.depth) * 14)
                            Image(systemName: "number")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isCurrent ? .green : (isAllowed ? Color.accentColor : .secondary))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(channel.name)
                                    .font(.body)
                                    .foregroundStyle(isAllowed ? .primary : .secondary)
                                if isCurrent {
                                    Text("Current channel")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if channel.isPasswordProtected {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel("Password required")
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isAllowed)
                    .accessibilityLabel("Move \(participant.displayName) to \(channel.name)")
                }
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !flattenedNodes.isEmpty)
            .searchable(text: $query, prompt: "Filter channels or users")
            .navigationTitle("Move to Channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 320, minHeight: 380)
        #endif
    }
}

/// Reusable latency indicator rendered in `MumboWorkspaceView.sidebarFooter` for both
/// active-voice and idle states.
struct SidebarLatencyBadgeView: View {
    let latencyMs: Int?
    let tier: MumboLatencyTier

    var body: some View {
        if let ms = latencyMs, let text = SidebarLatencyPresentation.displayText(latencyMs: ms) {
            HStack(spacing: 3) {
                Circle()
                    .fill(ChannelTreeView.latencyTierColor(tier))
                    .frame(width: 6, height: 6)
                Text(text)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(SidebarLatencyPresentation.accessibilityLabel(latencyMs: ms) ?? text)
            .accessibilityIdentifier(SidebarLatencyPresentation.accessibilityIdentifier)
            .help(SidebarLatencyPresentation.helpText)
        }
    }
}

private struct LiveSidebarLatencyBadge: View {
    @ObservedObject var latencyStore: MumboLatencyStore
    let activeBookmarkID: UUID?

    var body: some View {
        if let ms = latencyStore.serverLatencyMs {
            SidebarLatencyBadgeView(
                latencyMs: ms,
                tier: latencyStore.activeServerLatencyTier(activeBookmarkID: activeBookmarkID)
            )
        }
    }
}

private struct LiveLoopbackBannerContainer: View {
    let mode: MumboLoopbackMode
    let isOutputMuted: Bool
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let onStop: () -> Void

    var body: some View {
        MumboLoopbackBannerView(
            mode: mode,
            isOutputMuted: isOutputMuted,
            telemetry: audioTelemetry.loopbackTelemetry,
            onStop: onStop
        )
    }
}
