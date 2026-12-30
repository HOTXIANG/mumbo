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

/// Pure, offline-testable choice of the iOS / iPadOS workspace root.
///
/// Regular width keeps one split view mounted across login and logout, as macOS does.
/// Compact width shows the single-column Welcome screen until a server is connected.
public enum MumboAdaptiveWorkspaceLayout {
    public enum Root: Equatable, Sendable {
        case splitView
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
        if isConnected || isRegularWidth { return .splitView }
        return activePage == .audioMixer ? .audioMixer : .compactWelcome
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
    @State private var parentForNewChannel: MumboChannel?
    @State private var channelToEdit: MumboChannel?
    @State private var channelEditInitialTab: ChannelEditSheet.EditorTab = .general
    @State private var showingE2EESettings = false
    @State private var channelForInfo: MumboChannel?
    @State private var channelPendingDelete: MumboChannel?
    @State private var showingConnectionStats = false
    @State private var showingPreferences = false
    @State private var preferencesTab: MumboPreferencesTab = .profile
    @State private var showingStreamsPanel = false
    @State private var showingAdminAuth = false
    @State private var showingAccountAuth = false
    @State private var showingBanList = false
    @State private var showingRegisteredUsers = false
    @State private var moderationTarget: ParticipantModerationTarget?
    @State private var participantPendingBioReset: MumboParticipant?
    @State private var showingLogoutConfirmation = false
    @State private var directMessageTarget: MessagesView.DirectMessageTarget?
    @State private var movePickerParticipant: MumboParticipant?
    @State private var searchState = SidebarSearchState()
    @StateObject private var searchPullCooldown = SidebarSearchPullCooldown()
    @FocusState private var isSearchFocused: Bool
    @StateObject private var welcomeHubState = WelcomeHubState()
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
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
        store.serverInfo?.rootChannelID ?? "root"
    }

    private var selectedChannel: MumboChannel? {
        if let id = selectedChannelID, let match = store.channels.first(where: { $0.id == id }) {
            return match
        }
        if let activeID = store.activeChannelID, let match = store.channels.first(where: { $0.id == activeID }) {
            return match
        }
        return store.channels.first(where: { $0.id == rootChannelID }) ?? store.channels.first
    }

    private var isPTTActive: Bool {
        store.transmitMode == .ptt && store.activeChannelID != nil
    }

    private var workspaceStack: some View {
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
                macPersistentSplitView
                #else
                Group {
                    switch MumboAdaptiveWorkspaceLayout.root(
                        isConnected: store.isConnectedToServer,
                        isRegularWidth: isRegularWidth,
                        activePage: activePage
                    ) {
                    case .splitView:
                        adaptiveSplitView
                    case .audioMixer:
                        audioMixerPage
                    case .compactWelcome:
                        WelcomeView(store: store, preferences: preferences, hubState: welcomeHubState)
                    }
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
                            showingAccountAuth = true
                        }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(100)
                    .onTapGesture {
                        store.toast = nil
                    }
                }
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: store.toast?.id)
        .onAppear {
            store.bindPreferences(preferences)
        }
        .modifier(
            NotificationDestinationModifier(
                destination: store.pendingNotificationDestination,
                isConnected: store.isConnectedToServer,
                onHandle: handlePendingNotificationDestination
            )
        )
        #if os(macOS) && DEBUG
        .modifier(
            MumboUIReferenceCaptureHookModifier(
                onSetGoLiveTab: { captureGoLiveInitialTab = $0 },
                onSelectChannel: { selectedChannelID = $0 }
            )
        )
        #endif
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

    public var body: some View {
        workspaceStack
        .modifier(
            WorkspaceSearchLifecycleModifier(
                isConnected: store.isConnectedToServer,
                isSearchFocused: $isSearchFocused,
                channelFilterText: store.channelFilterText,
                animation: searchRevealAnimation,
                searchState: $searchState,
                onDisconnect: {
                    store.stopOutboundTyping()
                    directMessageTarget = nil
                    movePickerParticipant = nil
                    activePage = .channels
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
                preferencesTab = tab
            }
            #if os(macOS)
            openSettings()
            #else
            showingPreferences = true
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioSettings)) { _ in
            preferencesTab = .audio
            #if os(macOS)
            openSettings()
            #else
            showingPreferences = true
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioMixer)) { _ in
            #if os(macOS)
            openWindow(id: MumboWindowID.audioMixer)
            #else
            showingPreferences = false
            activePage = .audioMixer
            onWindowReopened?()
            #endif
        }
        .modifier(
            MumboMenuBarActionModifier(
                onOpenConnectionStats: {
                    guard store.isConnectedToServer else { return }
                    showingConnectionStats = true
                },
                onOpenAdminAuth: {
                    guard store.isConnectedToServer else { return }
                    showingAdminAuth = true
                },
                onOpenBanList: {
                    guard store.isConnectedToServer, store.isAdminAuthenticated else { return }
                    showingBanList = true
                },
                onOpenRegisteredUsers: {
                    guard store.isConnectedToServer, store.isAdminAuthenticated else { return }
                    showingRegisteredUsers = true
                },
                onCreateChannel: {
                    guard store.isConnectedToServer else { return }
                    if let root = store.channels.first(where: { $0.id == rootChannelID }) ?? store.channels.first {
                        parentForNewChannel = root
                    }
                },
                onOpenGoLive: {
                    guard store.isVoiceActive else { return }
                    store.isGoLiveSheetPresented = true
                }
            )
        )
        .sheet(isPresented: $store.isGoLiveSheetPresented, onDismiss: {
            store.dismissGoLiveSheet()
        }) {
            if let channel = store.channels.first(where: { $0.id == store.activeChannelID }) ?? selectedChannel {
                makeGoLiveSheet(for: channel)
            }
        }
        .sheet(isPresented: $showingConnectionStats) {
            UserStatsView(store: store)
        }
        #if !os(macOS)
        .sheet(isPresented: $showingPreferences) {
            PreferencesView(
                store: store,
                preferences: preferences,
                rackManager: rackManager,
                initialTab: preferencesTab,
                selectedTab: $preferencesTab,
                onOpenAudioMixer: {
                    showingPreferences = false
                    activePage = .audioMixer
                }
            )
        }
        #endif
        .sheet(isPresented: $showingStreamsPanel) {
            if let channel = selectedChannel {
                StreamPanelView(store: store, channel: channel)
            }
        }
        .sheet(isPresented: $showingE2EESettings) {
            E2EESettingsSheet(store: store)
        }
        .sheet(isPresented: $showingAdminAuth) {
            AdminAuthSheet(store: store)
        }
        .sheet(isPresented: $showingAccountAuth) {
            AccountAuthSheet(store: store)
        }
        .sheet(isPresented: $showingBanList) {
            BanListSheet(store: store)
        }
        .sheet(isPresented: $showingRegisteredUsers) {
            RegisteredUsersSheet(store: store)
        }
        .sheet(item: $moderationTarget) { target in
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
        .alert(
            "Reset User Bio?",
            isPresented: Binding(
                get: { participantPendingBioReset != nil },
                set: { if !$0 { participantPendingBioReset = nil } }
            ),
            presenting: participantPendingBioReset
        ) { participant in
            Button("Reset Bio", role: .destructive) {
                let target = participant
                participantPendingBioReset = nil
                Task {
                    await store.moderateResetUserBio(
                        userID: target.id,
                        displayName: target.displayName
                    )
                }
            }
            Button("Cancel", role: .cancel) {
                participantPendingBioReset = nil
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
        .sheet(item: $parentForNewChannel) { parent in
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
        .sheet(item: $channelToEdit) { channel in
            ChannelEditSheet(
                channel: channel,
                allChannels: store.channels,
                rootChannelID: rootChannelID,
                initialTab: channelEditInitialTab,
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
        .sheet(item: $channelForInfo) { channel in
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
                    channelEditInitialTab = .general
                    channelToEdit = channel
                },
                onTogglePin: {
                    store.togglePinChannel(channel.id)
                },
                onToggleHide: {
                    store.toggleHideChannel(channel.id)
                }
            )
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
        .sheet(item: $movePickerParticipant) { participant in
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
                    movePickerParticipant = nil
                    Task {
                        await store.moveParticipant(participant, to: targetChannel)
                    }
                }
            )
        }
        .alert(
            "Log Out & Clear Credentials?",
            isPresented: $showingLogoutConfirmation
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
                get: { channelPendingDelete != nil },
                set: { if !$0 { channelPendingDelete = nil } }
            ),
            presenting: channelPendingDelete
        ) { channel in
            Button("Delete", role: .destructive) {
                channelPendingDelete = nil
                Task { await store.deleteChannel(id: channel.id) }
            }
            Button("Cancel", role: .cancel) {
                channelPendingDelete = nil
            }
        } message: { channel in
            Text("Delete \"\(channel.name)\" permanently? Its LiveKit room will also be removed.")
        }
    }

    #if os(macOS)
    /// Single persistent `NavigationSplitView` across connected and disconnected states so
    /// logging out never destroys/recreates AppKit's `NSSplitViewController` or `NSToolbar`.
    private var macPersistentSplitView: some View {
        NavigationSplitView {
            Group {
                if store.isConnectedToServer {
                    connectedSidebarContent
                } else {
                    WelcomeSidebarContent(store: store, preferences: preferences, state: welcomeHubState)
                }
            }
            .navigationTitle("")
            .navigationSplitViewColumnWidth(min: 220, ideal: 292, max: 360)
        } detail: {
            Group {
                if store.isConnectedToServer {
                    detailView
                } else {
                    WelcomeDetailContent(store: store, preferences: preferences, state: welcomeHubState)
                }
            }
            .navigationTitle("")
            .toolbar {
                if store.isConnectedToServer {
                    macDetailTitleToolbarItem
                    macFlexibleToolbarSpacer
                    mainToolbarContent
                } else {
                    WelcomeDetailToolbarContent(state: welcomeHubState, store: store)
                }
            }
            .modifier(MacWindowToolbarBackgroundModifier())
        }
        .modifier(WelcomeModalsModifier(store: store, preferences: preferences, state: welcomeHubState))
    }

    @ToolbarContentBuilder
    private var macFlexibleToolbarSpacer: some ToolbarContent {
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
    #endif

    private var connectedSidebarContent: some View {
        let sections = store.filteredOrderedChannelSections
        return VStack(spacing: 0) {
                if searchState.shouldShowBar {
                    searchBar
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .top).combined(with: .opacity)
                        )
                }
                if store.hiddenChannelCount > 0 || store.showHiddenChannels {
                    hiddenChannelsBar
                    Divider()
                }
                ChannelTreeView(
                    nodes: sections.tree,
                    pinnedChannels: sections.pinned,
                    pinnedChannelIDs: store.pinnedChannelIDs,
                    hiddenChannelIDs: store.hiddenChannelIDs,
                    activeChannelID: store.activeChannelID,
                    selectedChannelID: selectedChannelID,
                    channelSwitchStore: store.channelSwitchStore,
                    rootChannelID: rootChannelID,
                    participantsByChannel: store.participantsByChannel,
                    onSelectChannel: { channel in
                        selectedChannelID = channel.id
                        activePage = .channels
                    },
                    onJoinChannel: { channel in
                        selectedChannelID = channel.id
                        activePage = .channels
                        Task { await store.joinChannel(channel, isUserInitiated: true) }
                    },
                    onCreateSubchannel: { parent in
                        parentForNewChannel = parent
                    },
                    onCopyChannelLink: { channel in
                        copyChannelLink(for: channel)
                    },
                    onEditChannel: { channel in
                        channelEditInitialTab = .general
                        channelToEdit = channel
                    },
                    onOpenACL: { channel in
                        channelEditInitialTab = .roleACL
                        channelToEdit = channel
                    },
                    onOpenE2EE: { _ in
                        showingE2EESettings = true
                    },
                    canManageACL: store.canManageChannelACL,
                    onShowChannelInfo: { channel in
                        channelForInfo = channel
                    },
                    onTogglePinChannel: { channel in
                        store.togglePinChannel(channel.id)
                    },
                    onToggleHideChannel: { channel in
                        store.toggleHideChannel(channel.id)
                    },
                    onDeleteChannel: { channel in
                        channelPendingDelete = channel
                    },
                    canDeleteChannel: { channel in
                        canDelete(channel)
                    },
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
                        openAudioMixer()
                    },
                    canModerate: store.canModerateParticipants,
                    canMoveParticipant: { participant, sourceID, targetID in
                        store.canMoveParticipant(
                            participant,
                            sourceChannelID: sourceID,
                            targetChannelID: targetID
                        )
                    },
                    movingParticipant: store.moveTargetParticipant,
                    onBeginMoveParticipant: { participant in
                        store.beginMoveParticipant(participant)
                    },
                    onPresentMovePicker: { participant in
                        #if os(macOS)
                        store.beginMoveParticipant(participant)
                        #else
                        movePickerParticipant = participant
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
                        withAnimation(searchRevealAnimation) {
                            searchState = candidate
                        }
                        if !candidate.shouldShowBar {
                            isSearchFocused = false
                        }
                    },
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
                        moderationTarget = ParticipantModerationTarget(
                            participant: participant,
                            action: .kick
                        )
                    },
                    onBanParticipant: { participant in
                        moderationTarget = ParticipantModerationTarget(
                            participant: participant,
                            action: .ban
                        )
                    },
                    onResetParticipantBio: { participant in
                        participantPendingBioReset = participant
                    },
                    socialPreferences: store.participantSocialPreferences,
                    onSetParticipantFriend: { id, isFriend in
                        store.setParticipantFriend(id: id, isFriend: isFriend)
                    },
                    onSetParticipantIgnored: { id, isIgnored in
                        Task { await store.setParticipantIgnored(id: id, isIgnored: isIgnored) }
                    },
                    onSetParticipantNote: { id, note in
                        store.setParticipantNote(id: id, note: note)
                    },
                    unreadCountsByChannel: store.unreadCountsByChannel,
                    unreadMentionCountsByChannel: store.unreadMentionCountsByChannel,
                    directConversations: store.directConversations,
                    onlineParticipantIDs: Set(store.serverParticipants.map(\.identity)),
                    directMessageCandidates: MumboDirectMessageCandidate.buildList(
                        presenceParticipants: store.serverParticipants,
                        channelParticipants: store.participantsByChannel.values.flatMap { $0 },
                        existingConversations: store.directConversations,
                        localIdentity: store.effectiveLocalIdentity,
                        ignoredIDs: store.ignoredParticipantIDs
                    ),
                    selectedDirectPeerIdentity: directMessageTarget?.identity,
                    onSelectDirectConversation: { conversation in
                        let resolved = resolveDirectPeerDisplayName(
                            peerIdentity: conversation.peerIdentity,
                            fallback: conversation.resolvedDisplayName
                        )
                        openDirectMessage(
                            identity: conversation.peerIdentity,
                            displayName: resolved
                        )
                    },
                    onStartNewDirectMessage: { candidate in
                        openDirectMessage(
                            identity: candidate.identity,
                            displayName: candidate.displayName
                        )
                    },
                    onExpandDirectMessagesSection: {
                        Task { await store.refreshDirectConversations() }
                    },
                    liveStreamCountByChannel: store.liveStreamCountByChannel,
                    onGoLive: { channel in
                        selectedChannelID = channel.id
                        store.isGoLiveSheetPresented = true
                    },
                    onWatchLive: { channel in
                        selectedChannelID = channel.id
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
                    onSendDirectMessage: { participant in
                        openDirectMessage(
                            identity: participant.id,
                            displayName: participant.displayName
                        )
                    },
                    onToggleIgnoreParticipant: { participant in
                        let next = !store.isParticipantIgnored(participant.id)
                        Task { await store.setParticipantIgnored(id: participant.id, isIgnored: next) }
                    },
                    isParticipantIgnored: { id in
                        store.isParticipantIgnored(id)
                    },
                    isPriorityDuckingEnabled: preferences.prioritySpeakerDuckingEnabled,
                    audioTelemetry: store.audioTelemetry,
                    avatarServerKey: store.currentServerKey ?? "",
                    avatarIdentity: store.effectiveLocalIdentity ?? "",
                    sessionScopeGeneration: store.sessionScopeGeneration,
                    userProfilesByID: store.userProfilesByID,
                    avatarVersionsByID: store.avatarVersionsByID,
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
                    onBlankAreaTap: {
                        dismissSidebarFocus()
                    }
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
                sidebarFooter
            }
            .background {
                blankAreaDismissTarget
            }
    }

    #if !os(macOS)
    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    /// Split view shared by iPhone (collapsed) and iPad. In regular width it stays mounted
    /// after logout and only swaps its column contents, so columns never collapse or jump.
    private var adaptiveSplitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            Group {
                if store.isConnectedToServer {
                    connectedSidebarContent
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
                    mainToolbarContent
                }
            }
        } detail: {
            Group {
                switch MumboAdaptiveWorkspaceLayout.detail(
                    isConnected: store.isConnectedToServer,
                    activePage: activePage
                ) {
                case .audioMixer:
                    audioMixerPage
                        .navigationTitle("")
                case .conversation:
                    detailView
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
                    mainToolbarContent
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(WelcomeModalsModifier(store: store, preferences: preferences, state: welcomeHubState))
        .onAppear {
            welcomeHubState.seedInitialSectionIfNeeded(hasBookmarks: !store.bookmarks.isEmpty)
        }
    }
    #endif

    #if os(macOS)
    @ToolbarContentBuilder
    private var macDetailTitleToolbarItem: some ToolbarContent {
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
    #endif

    private func handlePendingNotificationDestination() {
        guard store.isConnectedToServer,
              let destination = store.consumePendingNotificationDestination() else {
            return
        }
        switch destination {
        case let .channel(channelID):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            store.stopOutboundTyping()
            directMessageTarget = nil
            store.setFocusedDirectPeer(nil)
            selectedChannelID = channelID
            activePage = .channels
            store.setFocusedChannel(channelID)
            Task {
                await store.loadChannelHistory(channelID: channelID)
                await store.refreshChannelReadCursors(channelID: channelID)
            }
        case let .directMessage(peerIdentity, displayName):
            if selectedChannelID == nil {
                selectedChannelID = store.activeChannelID ?? store.channels.first?.id
            }
            activePage = .channels
            openDirectMessage(identity: peerIdentity, displayName: displayName)
        }
    }

    private func resolveDirectPeerDisplayName(peerIdentity: String, fallback: String) -> String {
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

    private func openDirectMessage(identity: String, displayName: String) {
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID != store.effectiveLocalIdentity else { return }
        if directMessageTarget?.identity != trimmedID {
            store.stopOutboundTyping()
        }
        let resolvedName = resolveDirectPeerDisplayName(peerIdentity: trimmedID, fallback: displayName)
        directMessageTarget = MessagesView.DirectMessageTarget(
            identity: trimmedID,
            displayName: resolvedName
        )
        store.setFocusedDirectPeer(trimmedID)
        Task {
            await store.loadDirectMessages(peerIdentity: trimmedID)
            await store.refreshDirectReadCursor(peerIdentity: trimmedID)
        }
    }

    private func openAudioMixer() {
        #if os(macOS)
        openWindow(id: MumboWindowID.audioMixer)
        #else
        activePage = .audioMixer
        #endif
    }

    /// Concentric `[Deafen | Mute | Leave]` row shared by the macOS and iOS / iPadOS toolbars.
    private var audioControlsRow: some View {
        HStack(spacing: 0) {
            macAudioToolbarButton(control: .deafen)
            macAudioToolbarButton(control: .mute)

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
                .help("Leave Voice Channel")
                .accessibilityLabel("Leave Voice Channel")
            }
        }
        .frame(height: MumboMacToolbarLayout.pillHeight)
    }

    #if !os(macOS)
    @ToolbarContentBuilder
    private var compactAudioPillToolbarItem: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                audioControlsRow
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                audioControlsRow
                    .modifier(ToolbarPillMaterialModifier())
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            audioControlsRow
                .modifier(ToolbarPillMaterialModifier())
        }
        #endif
    }
    #endif

    @ToolbarContentBuilder
    private var mainToolbarContent: some ToolbarContent {
        #if os(macOS)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                audioControlsRow
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                audioControlsRow
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            audioControlsRow
        }
        #endif
        #else
        compactAudioPillToolbarItem

        ToolbarItem(placement: .primaryAction) {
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
                    openAudioMixer()
                } label: {
                    Label("Audio Plugin Mixer", systemImage: "waveform.path.ecg")
                }

                Button {
                    InteractionFeedback.action()
                    showingPreferences = true
                } label: {
                    Label("Preferences", systemImage: "gearshape")
                }

                Divider()

                Button {
                    showingConnectionStats = true
                } label: {
                    Label("Connection Stats & Server Info", systemImage: "chart.bar.xaxis")
                }

                Menu {
                    Button {
                        showingAdminAuth = true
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
                            showingBanList = true
                        } label: {
                            Label("Ban List…", systemImage: "hand.raised.slash")
                        }
                        Button {
                            showingRegisteredUsers = true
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
                    if let root = store.channels.first(where: { $0.id == rootChannelID }) ?? store.channels.first {
                        parentForNewChannel = root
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
        #endif
    }

    private var audioMixerPage: some View {
        AudioPluginMixerView(
            rackManager: rackManager,
            store: store,
            backTitle: store.isConnectedToServer ? "Channels" : "Back",
            onBack: {
                activePage = .channels
            }
        )
    }

    private enum ToolbarAudioControl {
        case deafen
        case mute
    }

    private func macAudioToolbarButton(control: ToolbarAudioControl) -> some View {
        let isLocked: Bool = {
            switch control {
            case .deafen: return store.isServerDeafened
            case .mute: return store.isServerMuted || store.isServerDeafened
            }
        }()

        let title: String = {
            switch control {
            case .deafen:
                if store.isServerDeafened {
                    return "Deafened by server moderator"
                }
                return store.isDeafened ? "Undeafen" : "Deafen"
            case .mute:
                if store.isServerDeafened {
                    return "Muted and deafened by server moderator"
                }
                if store.isServerMuted {
                    return "Muted by server moderator"
                }
                return store.isMuted ? "Unmute" : "Mute"
            }
        }()

        let tooltip: String = {
            if isLocked {
                switch control {
                case .deafen: return "Deafened by server moderator — cannot undeafen locally"
                case .mute: return "Muted by server moderator — cannot unmute locally"
                }
            }
            return title
        }()

        return Button {
            InteractionFeedback.action()
            Task {
                switch control {
                case .deafen: await store.toggleDeafen()
                case .mute: await store.toggleMute()
                }
            }
        } label: {
            Group {
                switch control {
                case .deafen:
                    Image(systemName: (store.isDeafened || store.isServerDeafened) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(
                            store.isServerDeafened
                                ? Color.blue
                                : (store.isDeafened ? Color.red : Color.primary)
                        )
                case .mute:
                    Image(systemName: (store.isMuted || store.isServerMuted || store.isServerDeafened) ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(
                            (store.isServerMuted || store.isServerDeafened)
                                ? Color.blue
                                : (store.isDeafened
                                    ? Color.red
                                    : (store.isMuted ? Color.orange : Color.primary))
                        )
                }
            }
            .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(MacToolbarCompactIconButtonStyle())
        .disabled(isLocked)
        .accessibilityLabel(title)
        .help(tooltip)
    }

    private var searchRevealAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.28, dampingFraction: 0.86)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter channels or users", text: $store.channelFilterText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .accessibilityLabel("Filter channels or users")
                #if os(macOS)
                .onExitCommand {
                    handleSearchEscape()
                }
                #else
                .onKeyPress(.escape) {
                    handleSearchEscape()
                    return .handled
                }
                #endif
            if !store.channelFilterText.isEmpty {
                Button {
                    store.channelFilterText = ""
                    if !isSearchFocused {
                        withAnimation(searchRevealAnimation) {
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
            isSearchFocused = true
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var hiddenChannelsBar: some View {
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
            blankAreaDismissTarget
        }
    }

    @ViewBuilder
    private var blankAreaDismissTarget: some View {
        #if os(macOS)
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                dismissSidebarFocus()
            }
        #else
        Color.clear
        #endif
    }

    private func handleSearchEscape() {
        if store.channelFilterText.isEmpty {
            isSearchFocused = false
            withAnimation(searchRevealAnimation) {
                searchState.dismissIfEmpty()
            }
        } else {
            store.channelFilterText = ""
        }
    }

    private func dismissSidebarFocus() {
        SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: false,
            clearSearchFocus: {
                isSearchFocused = false
                withAnimation(searchRevealAnimation) {
                    searchState.dismissIfEmpty()
                }
            }
        )
    }

    @ViewBuilder
    private func sidebarLatencyBadge() -> some View {
        LiveSidebarLatencyBadge(
            latencyStore: store.latencyStore,
            activeBookmarkID: store.activeBookmark?.id
        )
    }

    private var sidebarFooter: some View {
        let showSignIn = MumboSidebarFooterPolicy.showsSignInButton(
            isConnectedToServer: store.isConnectedToServer,
            isSignedInToServerAccount: store.isSignedInToServerAccount,
            isCredentialStoreLocked: store.isCredentialStoreLocked
        )
        let showLeaveServer = MumboSidebarFooterPolicy.showsLeaveServerButton(
            isConnectedToServer: store.isConnectedToServer
        )
        return VStack(spacing: 6) {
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

                    sidebarLatencyBadge()
                }
            } else {
                HStack {
                    Text("Not in a voice channel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    sidebarLatencyBadge()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            blankAreaDismissTarget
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

    @ViewBuilder
    private var detailView: some View {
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
            }
            if store.isRecording {
                MumboRecordingBannerView()
            }
            if let channel = selectedChannel {
                let isJoined = (store.activeChannelID == channel.id)
                let channelLiveStreams = store.activeLiveStreams(for: channel.id)
                let canShareScreen = isJoined && store.channelMediaACL.allowScreenShare
                let canUseCamera = isJoined && store.channelMediaACL.allowVideo
                let streamCount = store.byteStreams(for: channel.id).count + store.byteTransferProgress.count
                let isLiveActive = store.isScreenShareEnabled || store.activeWhipSession != nil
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
                let splitBadgeLabel: String? = (isJoined ? store.splitStreamState.badgeLabel : nil)
                    ?? store.channelLiveMetaByChannel[channel.id]?.splitBadgeLabel
                let splitError: String? = isJoined ? store.splitStreamError : nil
                if !channelLiveStreams.isEmpty || (isJoined && !store.remoteVideoTracks.isEmpty) || (splitError != nil) {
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
                MessagesView(
                    channel: channel,
                    messages: directMessageTarget.map { store.directMessages(for: $0.identity) }
                        ?? store.timelineMessages(for: channel.id),
                    isJoined: isJoined,
                    localIdentity: store.effectiveLocalIdentity,
                    socialPreferences: store.participantSocialPreferences,
                    hasMoreHistory: store.chatHistoryHasMoreByChannel[channel.id] ?? false,
                    isLoadingHistory: store.isLoadingChatHistoryByChannel.contains(channel.id),
                    attachmentsByID: store.attachmentsByID,
                    directMessageTarget: directMessageTarget,
                    typingParticipantItems: directMessageTarget.map {
                        store.typingParticipants(forDirectPeer: $0.identity)
                    } ?? store.typingParticipants(forChannel: channel.id),
                    channelReadCursors: store.channelReadCursors(for: channel.id),
                    directPeerReceipt: directMessageTarget.flatMap { store.directPeerReceipt(for: $0.identity) },
                    channelParticipants: store.participantsByChannel[channel.id] ?? [],
                    presenceParticipants: store.serverParticipants,
                    mentionCandidates: store.mentionCandidates(
                        for: channel.id,
                        isDirectMessage: directMessageTarget != nil,
                        allDisplayName: MumboMentionUIStyle.localizedAllTokenLabel
                    ),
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
                    onLoadUserProfile: { userID in
                        try await store.fetchUserProfile(userID: userID)
                    },
                    onStartDirectMessageFromProfile: { participant in
                        openDirectMessage(identity: participant.id, displayName: participant.displayName)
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
                    },
                    isWindowActive: store.isApplicationActive,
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
                        openDirectMessage(identity: target.identity, displayName: target.displayName)
                    },
                    onRetryMessage: { failedMessage in
                        if failedMessage.kind == .directMessage, let peer = failedMessage.recipientID {
                            return await store.retryDirectMessage(clientMsgID: failedMessage.clientMsgID, peerIdentity: peer)
                        }
                        return await store.retryChatMessage(clientMsgID: failedMessage.clientMsgID, in: failedMessage.channelID)
                    },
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
                    isVoiceCallActive: store.isVoiceActive,
                    isAudioOutputMuted: store.isLoopbackOutputMuted,
                    isChannelE2EE: directMessageTarget == nil && store.isChannelE2EEEnabled(channelID: channel.id),
                    retentionPolicy: store.serverInfo?.retentionPolicy,
                    onLoadUserAvatar: { userID, knownETag in
                        try await store.loadUserAvatarData(userID: userID, knownETag: knownETag)
                    },
                    onCleanupGalleryPreviews: {
                        store.cleanupAttachmentPreviews()
                    },
                    canManageMessages: channel.myPermissions?.manageMessages ?? false,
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
                    guestDirectMessagesAllowed: store.serverInfo?.guestDirectMessages,
                    isSignedInAccount: store.isSignedInToServerAccount,
                    onOpenAccountAuth: {
                        showingAccountAuth = true
                    }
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
        .background(Color.secondarySystemBackground)
        .mumboScrollEdgeEffect(edges: .top, style: .soft, hasContent: true)
    }

    private func copyChannelLink(for channel: MumboChannel) {
        guard let baseURL = store.activeBookmark?.baseURLString else {
            store.showToast("Cannot copy link: no active server.", type: .error)
            return
        }
        do {
            let link = try MumboDeepLink.makeJoinURL(serverURL: baseURL, channelID: channel.id)
            Self.copyToPasteboard(link.absoluteString)
            store.showToast("Copied link for #\(channel.name)", type: .success)
        } catch {
            store.showToast("Failed to copy channel link: \(error.localizedDescription)", type: .error)
        }
    }

    private static func copyToPasteboard(_ text: String) {
        #if canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    private func canDelete(_ channel: MumboChannel) -> Bool {
        if channel.id == rootChannelID { return false }
        if store.childCount(of: channel.id) > 0 { return false }
        if !(store.participantsByChannel[channel.id] ?? []).isEmpty { return false }
        return true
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
                .opacity(isEnabled ? 1.0 : 0.45)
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
