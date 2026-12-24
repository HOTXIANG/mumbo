import MumboCore
import SwiftUI

/// Adaptive stateless split-view mirroring NeoMumble's macOS + iOS layout architecture.
public struct MumboRootView: View {
    public let serverInfo: MumboServerInfo?
    public let channels: [MumboChannel]
    public let participants: [MumboParticipant]
    public let connectionState: VoiceConnectionState
    public let isMuted: Bool
    public let isDeafened: Bool
    public let mcpDebugEndpoint: String?
    public let onSelectChannel: (MumboChannel) -> Void
    public let onToggleMute: () -> Void
    public let onToggleDeafen: () -> Void

    @State private var selectedChannelID: String?

    public init(
        serverInfo: MumboServerInfo?,
        channels: [MumboChannel],
        participants: [MumboParticipant] = [],
        connectionState: VoiceConnectionState = .disconnected,
        isMuted: Bool = false,
        isDeafened: Bool = false,
        mcpDebugEndpoint: String? = nil,
        onSelectChannel: @escaping (MumboChannel) -> Void = { _ in },
        onToggleMute: @escaping () -> Void = {},
        onToggleDeafen: @escaping () -> Void = {}
    ) {
        self.serverInfo = serverInfo
        self.channels = channels
        self.participants = participants
        self.connectionState = connectionState
        self.isMuted = isMuted
        self.isDeafened = isDeafened
        self.mcpDebugEndpoint = mcpDebugEndpoint
        self.onSelectChannel = onSelectChannel
        self.onToggleMute = onToggleMute
        self.onToggleDeafen = onToggleDeafen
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

/// Stateful workspace switching between `WelcomeView` and the connected `NavigationSplitView`.
public struct MumboWorkspaceView: View {
    @ObservedObject var store: MumboSessionStore

    @State private var selectedChannelID: String?
    @State private var parentForNewChannel: MumboChannel?
    @State private var channelPendingDelete: MumboChannel?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    private var rootChannelID: String {
        store.serverInfo?.rootChannelID ?? "root"
    }

    private var selectedChannel: MumboChannel? {
        guard let id = selectedChannelID ?? store.activeChannelID else { return nil }
        return store.channels.first(where: { $0.id == id })
    }

    private var isPTTActive: Bool {
        store.transmitMode == .ptt && store.activeChannelID != nil
    }

    public var body: some View {
        ZStack(alignment: .top) {
            if store.isConnectedToServer {
                connectedSplitView
            } else {
                WelcomeView(store: store)
            }

            if store.isConnectedToServer && isPTTActive && store.showPTTButton {
                PTTButton(isEnabled: true) { transmitting in
                    Task { await store.setPushToTalkTransmitting(transmitting) }
                }
            }

            #if os(macOS)
            if store.isConnectedToServer && isPTTActive {
                PTTKeyboardMonitor(isEnabled: true) { transmitting in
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
        .sheet(item: $parentForNewChannel) { parent in
            ChannelEditSheet(parentChannel: parent) { parentID, name, description, position, maxUsers in
                await store.createChannel(
                    parentID: parentID,
                    name: name,
                    description: description,
                    position: position,
                    maxUsers: maxUsers
                )
            }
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
        NavigationSplitView {
            VStack(spacing: 0) {
                searchBar
                Divider()
                ChannelTreeView(
                    nodes: store.filteredChannelTree,
                    activeChannelID: store.activeChannelID,
                    selectedChannelID: selectedChannelID,
                    rootChannelID: rootChannelID,
                    participantsByChannel: store.participantsByChannel,
                    onSelectChannel: { channel in
                        selectedChannelID = channel.id
                    },
                    onJoinChannel: { channel in
                        selectedChannelID = channel.id
                        Task { await store.joinChannel(channel) }
                    },
                    onCreateSubchannel: { parent in
                        parentForNewChannel = parent
                    },
                    onDeleteChannel: { channel in
                        channelPendingDelete = channel
                    },
                    canDeleteChannel: { channel in
                        canDelete(channel)
                    }
                )
                Divider()
                sidebarFooter
            }
            .navigationTitle(store.serverInfo?.name ?? "Mumbo")
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        if let root = store.channels.first(where: { $0.id == rootChannelID }) ?? store.channels.first {
                            parentForNewChannel = root
                        }
                    } label: {
                        Label("New Channel", systemImage: "plus")
                    }
                    .help("Create a channel")

                    Button {
                        Task { await store.refreshChannelsAndPresence() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .help("Refresh channels and presence")

                    Button {
                        Task { await store.disconnectFromServer() }
                    } label: {
                        Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .help("Disconnect from server")
                }
            }
        } detail: {
            detailView
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter channels or users", text: $store.channelFilterText)
                .textFieldStyle(.plain)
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
        .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(8)
    }

    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            Button {
                InteractionFeedback.action()
                Task { await store.toggleMute() }
            } label: {
                Image(systemName: store.isMuted ? "mic.slash.fill" : "mic.fill")
                    .foregroundStyle(store.isMuted ? .red : .primary)
            }
            .buttonStyle(.bordered)
            .help(store.isMuted ? "Unmute" : "Mute")

            Button {
                InteractionFeedback.action()
                Task { await store.toggleDeafen() }
            } label: {
                Image(systemName: store.isDeafened ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(store.isDeafened ? .red : .primary)
            }
            .buttonStyle(.bordered)
            .help(store.isDeafened ? "Undeafen" : "Deafen")

            Spacer()

            if let ms = store.serverLatencyMs {
                Text("\(ms) ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if store.activeChannelID != nil {
                Button {
                    Task { await store.leaveChannel() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .foregroundStyle(.white)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .help("Leave voice channel")
            }
        }
        .padding(8)
    }

    @ViewBuilder
    private var detailView: some View {
        if let channel = selectedChannel {
            let participants = store.participantsByChannel[channel.id] ?? []
            let isJoined = store.activeChannelID == channel.id

            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 8) {
                        Image(systemName: isJoined ? "waveform.circle.fill" : "waveform")
                            .font(.system(size: 46))
                            .foregroundStyle(isJoined ? .green : Color.accentColor)
                        Text(channel.name)
                            .font(.title2.weight(.semibold))
                        if !channel.description.isEmpty {
                            Text(channel.description)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        Text("Room: \(channel.roomName)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        MumboConnectionBadge(connectionState: isJoined ? store.connectionState : .disconnected)
                    }

                    HStack(spacing: 12) {
                        if isJoined {
                            Button(role: .destructive) {
                                Task { await store.leaveChannel() }
                            } label: {
                                Label("Leave Voice", systemImage: "phone.down.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                        } else {
                            Button {
                                Task { await store.joinChannel(channel) }
                            } label: {
                                Label("Join Voice", systemImage: "phone.connection")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.isLoading)
                        }

                        Button {
                            parentForNewChannel = channel
                        } label: {
                            Label("New Sub-channel", systemImage: "plus.circle")
                        }
                        .buttonStyle(.bordered)
                    }

                    audioControlsCard
                    participantsCard(participants)
                }
                .padding(24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Color.secondarySystemBackground)
        } else {
            ContentUnavailableView(
                "Select a Channel",
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text("Select a channel in the sidebar, or double-click to join its LiveKit voice room.")
            )
        }
    }

    private var audioControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Transmit Mode", systemImage: "mic.badge.waveform")
                .font(.headline)

            Picker("Mode", selection: $store.transmitMode) {
                Text("Voice Activity").tag(MumboTransmitMode.vad)
                Text("Push to Talk").tag(MumboTransmitMode.ptt)
            }
            .pickerStyle(.segmented)

            if store.transmitMode == .ptt {
                Toggle("Show Floating PTT Button", isOn: $store.showPTTButton)
                #if os(macOS)
                Text("Hold Spacebar to transmit when connected to a voice channel.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func participantsCard(_ participants: [MumboParticipant]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Participants", systemImage: "person.2.fill")
                    .font(.headline)
                Spacer()
                Text("\(participants.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if participants.isEmpty {
                Text("No one is currently in this channel.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(participants) { participant in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(participant.talkingState == .talking ? Color.green : Color.systemGray3)
                            .frame(width: 10, height: 10)
                        Text(participant.displayName)
                            .font(.subheadline)
                        Text("@\(participant.id)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if participant.isDeafened {
                            Image(systemName: "speaker.slash.fill")
                                .foregroundStyle(.secondary)
                        } else if participant.isMuted {
                            Image(systemName: "mic.slash.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func canDelete(_ channel: MumboChannel) -> Bool {
        if channel.id == rootChannelID { return false }
        if store.childCount(of: channel.id) > 0 { return false }
        if !(store.participantsByChannel[channel.id] ?? []).isEmpty { return false }
        return true
    }
}

public struct MumboConnectionBadge: View {
    public let connectionState: VoiceConnectionState

    public init(connectionState: VoiceConnectionState) {
        self.connectionState = connectionState
    }

    public var body: some View {
        switch connectionState {
        case .disconnected:
            Label("Not in voice", systemImage: "bolt.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .connecting(roomName):
            Label("Connecting to \(roomName)…", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption)
                .foregroundStyle(.orange)
        case let .connected(roomName):
            Label("Connected: \(roomName)", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}
