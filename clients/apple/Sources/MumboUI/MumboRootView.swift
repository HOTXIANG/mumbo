import MumboCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Adaptive stateless split-view preserved for compatibility & previews.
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
            .navigationTitle(serverInfo?.name ?? "Mumbo")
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
        case mute
        case deafen
        case leave
    }

    public enum CompactPrimaryItem: String, CaseIterable, Equatable, Sendable {
        case mute
        case deafen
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

/// NeoMumble-styled workspace switching between `WelcomeView`, the connected `NavigationSplitView`,
/// and the standalone `AudioPluginMixerView` page (on iOS/iPadOS; macOS opens a dedicated `Window`).
public struct MumboWorkspaceView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var selectedChannelID: String?
    @State private var activePage: MumboWorkspacePage
    @State private var parentForNewChannel: MumboChannel?
    @State private var channelToEdit: MumboChannel?
    @State private var channelForInfo: MumboChannel?
    @State private var channelPendingDelete: MumboChannel?
    @State private var showingConnectionStats = false
    @State private var showingPreferences = false
    @State private var preferencesTab: MumboPreferencesTab = .profile
    @State private var showingStreamsPanel = false
    @State private var showingAdminAuth = false
    @State private var showingBanList = false
    @State private var showingRegisteredUsers = false
    @State private var moderationTarget: ParticipantModerationTarget?
    @State private var participantPendingBioReset: MumboParticipant?
    @State private var showingLogoutConfirmation = false
    @State private var directMessageTarget: MessagesView.DirectMessageTarget?
    @FocusState private var isSearchFocused: Bool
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

    public var body: some View {
        ZStack(alignment: .top) {
            if store.isConnectedToServer {
                connectedSplitView
            } else if activePage == .audioMixer {
                audioMixerPage
            } else {
                WelcomeView(store: store, preferences: preferences)
            }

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
                ToastView(toast: toast)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(100)
                    .onTapGesture {
                        store.toast = nil
                    }
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: store.toast?.id)
        .onAppear {
            store.bindPreferences(preferences)
        }
        .onChange(of: store.isConnectedToServer) { _, connected in
            if !connected {
                directMessageTarget = nil
                activePage = .channels
            }
        }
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
            showingPreferences = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioSettings)) { _ in
            preferencesTab = .audio
            showingPreferences = true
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
                GoLiveSheetView(
                    store: store,
                    preferences: preferences,
                    channel: channel
                )
            }
        }
        .sheet(isPresented: $showingConnectionStats) {
            UserStatsView(store: store)
        }
        .sheet(isPresented: $showingPreferences) {
            PreferencesView(
                store: store,
                preferences: preferences,
                rackManager: rackManager,
                initialTab: preferencesTab,
                selectedTab: $preferencesTab,
                onOpenAudioMixer: {
                    #if os(macOS)
                    openWindow(id: MumboWindowID.audioMixer)
                    #else
                    showingPreferences = false
                    activePage = .audioMixer
                    #endif
                }
            )
        }
        .sheet(isPresented: $showingStreamsPanel) {
            if let channel = selectedChannel {
                StreamPanelView(store: store, channel: channel)
            }
        }
        .sheet(isPresented: $showingAdminAuth) {
            AdminAuthSheet(store: store)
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
                availableRoles: store.rbacRoles,
                canEditRoleACL: store.canManageChannelACL,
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

    private var connectedSplitView: some View {
        let sections = store.filteredOrderedChannelSections
        return NavigationSplitView {
            VStack(spacing: 0) {
                searchBar
                if store.hiddenChannelCount > 0 || store.showHiddenChannels {
                    hiddenChannelsBar
                }
                Divider()
                ChannelTreeView(
                    nodes: sections.tree,
                    pinnedChannels: sections.pinned,
                    pinnedChannelIDs: store.pinnedChannelIDs,
                    hiddenChannelIDs: store.hiddenChannelIDs,
                    activeChannelID: store.activeChannelID,
                    selectedChannelID: selectedChannelID,
                    switchTransition: store.channelSwitchTransition,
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
                        channelToEdit = channel
                    },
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
                    movingParticipant: store.moveTargetParticipant,
                    onBeginMoveParticipant: { participant in
                        store.beginMoveParticipant(participant)
                    },
                    onCancelMoveParticipant: {
                        store.cancelMoveParticipant()
                    },
                    onMoveParticipantToChannel: { _, targetChannel in
                        Task { await store.confirmMoveParticipant(to: targetChannel) }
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
                        directMessageTarget = MessagesView.DirectMessageTarget(
                            identity: participant.id,
                            displayName: participant.displayName
                        )
                        store.setFocusedDirectPeer(participant.id)
                        Task { await store.loadDirectMessages(peerIdentity: participant.id) }
                    },
                    onToggleIgnoreParticipant: { participant in
                        let next = !store.isParticipantIgnored(participant.id)
                        Task { await store.setParticipantIgnored(id: participant.id, isIgnored: next) }
                    },
                    isParticipantIgnored: { id in
                        store.isParticipantIgnored(id)
                    },
                    isPriorityDuckingEnabled: preferences.prioritySpeakerDuckingEnabled,
                    serverLatencyMs: store.serverLatencyMs,
                    serverLatencyTier: store.activeServerLatencyTier,
                    avatarServerKey: store.currentServerKey ?? "",
                    avatarIdentity: store.activeBookmark?.identity ?? "",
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
                    Task { await MumboAvatarDecodeBatcher.shared.clearAll() }
                }
                Divider()
                sidebarFooter
            }
            .background {
                blankAreaDismissTarget
            }
            .navigationTitle(store.serverInfo?.name ?? "Mumbo")
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)
            #if !os(macOS)
            .toolbar {
                mainToolbarContent
            }
            #endif
        } detail: {
            #if os(macOS)
            detailView
                .toolbar {
                    mainToolbarContent
                }
            #else
            if activePage == .audioMixer {
                audioMixerPage
            } else {
                detailView
            }
            #endif
        }
    }

    private func openAudioMixer() {
        #if os(macOS)
        openWindow(id: MumboWindowID.audioMixer)
        #else
        activePage = .audioMixer
        #endif
    }

    @ToolbarContentBuilder
    private var mainToolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            macAudioToolbarButton(control: .mute)
            macAudioToolbarButton(control: .deafen)

            if store.isVoiceActive {
                Button(role: .destructive) {
                    InteractionFeedback.action()
                    Task { await store.leaveChannel() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 22)
                        .background(Color.red, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.borderless)
                .help("Leave Voice Channel")
                .accessibilityLabel("Leave Voice Channel")
            }

            #if !os(macOS)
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
                                : "Operator Sign In…",
                            systemImage: store.isAdminAuthenticated ? "person.badge.shield.checkmark" : "key.fill"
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
            #endif
        }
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
                        .font(.system(size: 16))
                        .foregroundStyle(
                            store.isServerDeafened
                                ? Color.blue
                                : (store.isDeafened ? Color.red : Color.primary)
                        )
                case .mute:
                    Image(systemName: (store.isMuted || store.isServerMuted || store.isServerDeafened) ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 16))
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
            .frame(width: 30, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isLocked)
        .accessibilityLabel(title)
        .help(tooltip)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter channels or users", text: $store.channelFilterText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
            if !store.channelFilterText.isEmpty {
                Button {
                    store.channelFilterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.systemGray5)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onTapGesture {
                    isSearchFocused = true
                }
        }
        .padding(8)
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

    private func dismissSidebarFocus() {
        SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: false,
            clearSearchFocus: {
                isSearchFocused = false
            }
        )
    }

    @ViewBuilder
    private func sidebarLatencyBadge(ms: Int) -> some View {
        SidebarLatencyBadgeView(
            latencyMs: ms,
            tier: store.activeServerLatencyTier
        )
    }

    private var sidebarFooter: some View {
        VStack(spacing: 6) {
            if let identity = store.resolvedIdentity {
                HStack(spacing: 6) {
                    Image(systemName: store.isCredentialStoreLocked ? "lock.fill" : (identity.isGuest ? "person.crop.circle" : "checkmark.shield.fill"))
                        .font(.caption2)
                        .foregroundStyle(store.isCredentialStoreLocked ? Color.orange : (identity.isGuest ? Color.secondary : Color.accentColor))
                    Text("\(identity.identityTypeLabel) · \(identity.userID)")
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
                    Spacer()
                    Button {
                        showingLogoutConfirmation = true
                    } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Log out and clear stored credentials")
                    .accessibilityLabel("Log out and clear stored credentials")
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

                    if let ms = store.serverLatencyMs {
                        sidebarLatencyBadge(ms: ms)
                    }
                }
            } else {
                HStack {
                    Text("Not in a voice channel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let ms = store.serverLatencyMs {
                        sidebarLatencyBadge(ms: ms)
                    }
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
                MumboLoopbackBannerView(
                    mode: store.loopbackMode,
                    isOutputMuted: store.isLoopbackOutputMuted,
                    telemetry: store.loopbackTelemetry,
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
                activeChannelVoiceBar(channel: channel, isJoined: isJoined)
                if !channelLiveStreams.isEmpty || (isJoined && !store.remoteVideoTracks.isEmpty) {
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
                        }
                    )
                }
                Divider()
                MessagesView(
                    channel: channel,
                    messages: store.timelineMessages(for: channel.id),
                    isJoined: isJoined,
                    localIdentity: store.activeBookmark?.identity,
                    socialPreferences: store.participantSocialPreferences,
                    hasMoreHistory: store.chatHistoryHasMoreByChannel[channel.id] ?? false,
                    isLoadingHistory: store.isLoadingChatHistoryByChannel.contains(channel.id),
                    attachmentsByID: store.attachmentsByID,
                    directMessageTarget: directMessageTarget,
                    onClearDirectMessageTarget: {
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
                    onSendDirectMessage: { target, text, attachmentIDs in
                        await store.sendDirectMessage(
                            to: target.identity,
                            displayName: target.displayName,
                            body: text,
                            attachmentIDs: attachmentIDs
                        )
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
                    onLoadAttachmentData: { id, variant in
                        try await store.loadAttachmentData(id: id, variant: variant)
                    },
                    onCleanupGalleryPreviews: {
                        store.cleanupAttachmentPreviews()
                    }
                )
                .task(id: channel.id) {
                    store.setFocusedChannel(channel.id)
                    await store.loadChannelHistory(channelID: channel.id)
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
    }

    private func activeChannelVoiceBar(channel: MumboChannel, isJoined: Bool) -> some View {
        let canShareScreen = isJoined && store.channelMediaACL.allowScreenShare
        let canUseCamera = isJoined && store.channelMediaACL.allowVideo
        let streamCount = store.byteStreams(for: channel.id).count + store.byteTransferProgress.count

        return HStack(spacing: 10) {
            Image(systemName: "number")
                .font(.title3.weight(.semibold))
                .foregroundStyle(isJoined ? .green : Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(channel.name)
                    .font(.headline)
                HStack(spacing: 8) {
                    if !store.channelSwitchTransition.isIdle {
                        ChannelSwitchStatusCapsule(
                            transition: store.channelSwitchTransition,
                            onRetry: {
                                if let targetID = store.channelSwitchTransition.targetChannelID,
                                   let target = store.channels.first(where: { $0.id == targetID }) {
                                    Task { await store.joinChannel(target, isUserInitiated: true) }
                                }
                            },
                            onDismiss: {
                                store.dismissChannelSwitchFailure()
                            }
                        )
                    } else {
                        MumboConnectionBadge(
                            connectionState: isJoined ? store.connectionState : .disconnected,
                            channelDisplayName: isJoined ? channel.name : nil
                        )
                    }
                    if !channel.description.isEmpty {
                        Text("· \(channel.description)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()

            Button {
                channelForInfo = channel
            } label: {
                Image(systemName: "info.circle")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Channel Info & Description")
            .accessibilityLabel("Channel Info")

            Button {
                channelToEdit = channel
            } label: {
                Image(systemName: "pencil")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Edit Channel")
            .accessibilityLabel("Edit Channel")

            Button {
                store.togglePinChannel(channel.id)
            } label: {
                Image(systemName: store.isChannelPinned(channel.id) ? "pin.fill" : "pin")
                    .font(.caption)
                    .foregroundStyle(store.isChannelPinned(channel.id) ? Color.accentColor : .primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(store.isChannelPinned(channel.id) ? "Unpin Channel" : "Pin Channel")
            .accessibilityLabel(store.isChannelPinned(channel.id) ? "Unpin Channel" : "Pin Channel")

            if isJoined {
                Button {
                    store.isGoLiveSheetPresented = true
                } label: {
                    Label(
                        (store.isScreenShareEnabled || store.activeWhipSession != nil) ? "Live" : "Go Live",
                        systemImage: "dot.radiowaves.left.and.right"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint((store.isScreenShareEnabled || store.activeWhipSession != nil) ? LiveStageVisualTokens.liveRedColor : nil)
                .controlSize(.small)
                .help("Broadcast screen share or WHIP stream (⌘⇧G)")
                .accessibilityLabel("Go Live")

                Button {
                    Task { await store.toggleScreenShare() }
                } label: {
                    Label(
                        store.isScreenShareEnabled ? "Stop Share" : "Share",
                        systemImage: store.isScreenShareEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle"
                    )
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(store.isScreenShareEnabled ? .accentColor : nil)
                .controlSize(.small)
                .disabled(!canShareScreen && !store.isScreenShareEnabled)
                .help(canShareScreen ? "Toggle screen sharing" : "Screen sharing is disabled by channel ACL or SFU permissions")

                Button {
                    Task { await store.toggleCamera() }
                } label: {
                    Label(
                        store.isCameraEnabled ? "Cam Off" : "Camera",
                        systemImage: store.isCameraEnabled ? "video.fill" : "video.slash"
                    )
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(store.isCameraEnabled ? .accentColor : nil)
                .controlSize(.small)
                .disabled(!canUseCamera && !store.isCameraEnabled)
                .help(canUseCamera ? "Toggle camera video" : "Camera video is disabled by channel ACL or SFU permissions")

                Button {
                    showingStreamsPanel = true
                } label: {
                    Label(
                        streamCount > 0 ? "Streams (\(streamCount))" : "Streams",
                        systemImage: "arrow.up.arrow.down.circle"
                    )
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open Text & Byte Streams panel")
            }

            if !isJoined {
                Button {
                    Task { await store.joinChannel(channel) }
                } label: {
                    Label("Join Voice", systemImage: "phone.connection")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(
                    ChannelSwitchPresentation.isJoinButtonDisabled(
                        channelID: channel.id,
                        transition: store.channelSwitchTransition,
                        isLoading: store.isLoading
                    )
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) {
            if !store.channelSwitchTransition.isIdle {
                ChannelSwitchProgressBar(transition: store.channelSwitchTransition)
                    .padding(.horizontal, 0)
            }
        }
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
