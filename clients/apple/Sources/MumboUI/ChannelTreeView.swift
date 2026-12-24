import MumboCore
import SwiftUI

/// Hierarchical channel tree preserving NeoMumble's compact macOS / touch-friendly iOS metrics.
public struct ChannelTreeView: View {
    public let nodes: [MumboChannelNode]
    public let activeChannelID: String?
    public let participantsByChannel: [String: [MumboParticipant]]
    public let onSelectChannel: (MumboChannel) -> Void

    @State private var collapsedChannelIDs: Set<String> = []

    public init(
        nodes: [MumboChannelNode],
        activeChannelID: String? = nil,
        participantsByChannel: [String: [MumboParticipant]] = [:],
        onSelectChannel: @escaping (MumboChannel) -> Void
    ) {
        self.nodes = nodes
        self.activeChannelID = activeChannelID
        self.participantsByChannel = participantsByChannel
        self.onSelectChannel = onSelectChannel
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MumboChannelMetrics.rowSpacing) {
                ForEach(visibleNodes(from: nodes, depth: 0), id: \.node.id) { entry in
                    ChannelRowView(
                        node: entry.node,
                        depth: entry.depth,
                        isActive: entry.node.id == activeChannelID,
                        isCollapsed: collapsedChannelIDs.contains(entry.node.id),
                        participants: participantsByChannel[entry.node.id] ?? [],
                        onToggleCollapse: {
                            toggleCollapse(entry.node.id)
                        },
                        onSelect: {
                            onSelectChannel(entry.node.channel)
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
    let isCollapsed: Bool
    let participants: [MumboParticipant]
    let onToggleCollapse: () -> Void
    let onSelect: () -> Void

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

                if !participants.isEmpty {
                    Text("\(participants.count)")
                        .font(.caption2)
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
                isActive ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            ForEach(participants) { participant in
                HStack(spacing: 6) {
                    Circle()
                        .fill(participant.talkingState == .talking ? Color.green : Color.systemGray3)
                        .frame(width: 8, height: 8)
                    Text(participant.displayName)
                        .font(.system(size: MumboChannelMetrics.fontSize - 1))
                        .foregroundStyle(.secondary)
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
