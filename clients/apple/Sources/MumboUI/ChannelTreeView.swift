import MumboCore
import SwiftUI

/// Hierarchical channel tree preserving NeoMumble's compact macOS / touch-friendly iOS metrics.
public struct ChannelTreeView: View {
    public let nodes: [MumboChannelNode]
    public let activeChannelID: String?
    public let selectedChannelID: String?
    public let rootChannelID: String
    public let participantsByChannel: [String: [MumboParticipant]]
    public let onSelectChannel: (MumboChannel) -> Void
    public let onJoinChannel: ((MumboChannel) -> Void)?
    public let onCreateSubchannel: ((MumboChannel) -> Void)?
    public let onDeleteChannel: ((MumboChannel) -> Void)?
    public let canDeleteChannel: ((MumboChannel) -> Bool)?

    @State private var collapsedChannelIDs: Set<String> = []

    public init(
        nodes: [MumboChannelNode],
        activeChannelID: String? = nil,
        selectedChannelID: String? = nil,
        rootChannelID: String = "root",
        participantsByChannel: [String: [MumboParticipant]] = [:],
        onSelectChannel: @escaping (MumboChannel) -> Void,
        onJoinChannel: ((MumboChannel) -> Void)? = nil,
        onCreateSubchannel: ((MumboChannel) -> Void)? = nil,
        onDeleteChannel: ((MumboChannel) -> Void)? = nil,
        canDeleteChannel: ((MumboChannel) -> Bool)? = nil
    ) {
        self.nodes = nodes
        self.activeChannelID = activeChannelID
        self.selectedChannelID = selectedChannelID
        self.rootChannelID = rootChannelID
        self.participantsByChannel = participantsByChannel
        self.onSelectChannel = onSelectChannel
        self.onJoinChannel = onJoinChannel
        self.onCreateSubchannel = onCreateSubchannel
        self.onDeleteChannel = onDeleteChannel
        self.canDeleteChannel = canDeleteChannel
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MumboChannelMetrics.rowSpacing) {
                ForEach(visibleNodes(from: nodes, depth: 0), id: \.node.id) { entry in
                    let channel = entry.node.channel
                    let participants = participantsByChannel[entry.node.id] ?? []
                    let deletable = canDeleteChannel?(channel) ?? (
                        channel.id != rootChannelID
                            && entry.node.children.isEmpty
                            && participants.isEmpty
                    )

                    ChannelRowView(
                        node: entry.node,
                        depth: entry.depth,
                        isActive: entry.node.id == activeChannelID,
                        isSelected: entry.node.id == selectedChannelID,
                        isCollapsed: collapsedChannelIDs.contains(entry.node.id),
                        participants: participants,
                        deletable: deletable,
                        onToggleCollapse: {
                            toggleCollapse(entry.node.id)
                        },
                        onSelect: {
                            onSelectChannel(channel)
                        },
                        onJoin: {
                            (onJoinChannel ?? onSelectChannel)(channel)
                        },
                        onCreateSubchannel: onCreateSubchannel.map { handler in
                            { handler(channel) }
                        },
                        onDelete: onDeleteChannel.map { handler in
                            { handler(channel) }
                        }
                    )
                }
            }
            .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
            .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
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

private struct ChannelRowView: View {
    let node: MumboChannelNode
    let depth: Int
    let isActive: Bool
    let isSelected: Bool
    let isCollapsed: Bool
    let participants: [MumboParticipant]
    let deletable: Bool
    let onToggleCollapse: () -> Void
    let onSelect: () -> Void
    let onJoin: () -> Void
    let onCreateSubchannel: (() -> Void)?
    let onDelete: (() -> Void)?

    private var rowBackgroundColor: Color {
        if isActive {
            return Color.accentColor.opacity(0.18)
        }
        if isSelected {
            return Color.primary.opacity(0.08)
        }
        return .clear
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if !node.children.isEmpty {
                    Button(action: onToggleCollapse) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isCollapsed ? "Expand \(node.channel.name)" : "Collapse \(node.channel.name)")
                } else {
                    Spacer().frame(width: 14)
                }

                Image(systemName: isActive ? "waveform.circle.fill" : "speaker.wave.2")
                    .font(.system(size: MumboChannelMetrics.iconSize))
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)

                Text(node.channel.name)
                    .font(.system(size: MumboChannelMetrics.fontSize, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)

                Spacer()

                if node.channel.maxUsers > 0 {
                    Text("\(participants.count)/\(node.channel.maxUsers)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(participants.count >= node.channel.maxUsers ? .orange : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.systemGray5, in: Capsule())
                } else if !participants.isEmpty {
                    Text("\(participants.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.systemGray5, in: Capsule())
                }
            }
            .padding(.leading, CGFloat(depth) * MumboChannelMetrics.indentUnit)
            .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
            .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
            .frame(minHeight: MumboChannelMetrics.contentHeight)
            .background(
                rowBackgroundColor,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: onJoin)
            .onTapGesture(count: 1, perform: onSelect)
            .contextMenu {
                Button(action: onJoin) {
                    Label(isActive ? "Rejoin Channel" : "Join Channel", systemImage: "phone.connection")
                }
                if let onCreateSubchannel {
                    Button(action: onCreateSubchannel) {
                        Label("Create Sub-channel", systemImage: "plus.circle")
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
                HStack(spacing: 6) {
                    Circle()
                        .fill(participant.talkingState == .talking ? Color.green : Color.systemGray3)
                        .frame(width: 8, height: 8)
                    Text(participant.displayName)
                        .font(.system(size: MumboChannelMetrics.fontSize - 1))
                        .foregroundStyle(participant.talkingState == .talking ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer()
                    if participant.isMuted || participant.isDeafened {
                        Image(systemName: participant.isDeafened ? "speaker.slash.fill" : "mic.slash.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, CGFloat(depth + 1) * MumboChannelMetrics.indentUnit + 20)
                .padding(.vertical, 2)
            }
        }
    }
}
