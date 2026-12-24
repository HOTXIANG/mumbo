import MumboCore
import SwiftUI

/// Adaptive root split-view mirroring NeoMumble's macOS + iOS layout architecture.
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
                    statusBadge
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

    @ViewBuilder
    private var statusBadge: some View {
        switch connectionState {
        case .disconnected:
            Label("Disconnected", systemImage: "bolt.slash")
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
