import MumboCore
import SwiftUI

/// Hierarchical channel tree ported from NeoMumble's `ChannelRowView` / `UserRowView` / `TalkingAvatarView`.
public struct ChannelTreeView: View {
    public let nodes: [MumboChannelNode]
    public let pinnedChannels: [MumboChannel]
    public let pinnedChannelIDs: Set<String>
    public let hiddenChannelIDs: Set<String>
    public let activeChannelID: String?
    public let selectedChannelID: String?
    public let rootChannelID: String
    public let participantsByChannel: [String: [MumboParticipant]]
    public let onSelectChannel: (MumboChannel) -> Void
    public let onJoinChannel: ((MumboChannel) -> Void)?
    public let onCreateSubchannel: ((MumboChannel) -> Void)?
    public let onCopyChannelLink: ((MumboChannel) -> Void)?
    public let onEditChannel: ((MumboChannel) -> Void)?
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
    public let movingParticipant: MumboParticipant?
    public let onBeginMoveParticipant: ((MumboParticipant) -> Void)?
    public let onCancelMoveParticipant: (() -> Void)?
    public let onMoveParticipantToChannel: ((MumboParticipant, MumboChannel) -> Void)?
    public let onToggleServerMute: ((MumboParticipant) -> Void)?
    public let onToggleServerDeafen: ((MumboParticipant) -> Void)?
    public let onTogglePrioritySpeaker: ((MumboParticipant) -> Void)?
    public let onKickParticipant: ((MumboParticipant) -> Void)?
    public let onBanParticipant: ((MumboParticipant) -> Void)?
    public let onResetParticipantBio: ((MumboParticipant) -> Void)?
    public let unreadCountsByChannel: [String: Int]
    public let onSendDirectMessage: ((MumboParticipant) -> Void)?
    public let onToggleIgnoreParticipant: ((MumboParticipant) -> Void)?
    public let isParticipantIgnored: ((String) -> Bool)?
    public let isPriorityDuckingEnabled: Bool
    public let serverLatencyMs: Int?
    public let serverLatencyTier: MumboLatencyTier

    @State private var collapsedChannelIDs: Set<String> = []
    @State private var popoverParticipantID: String?

    public init(
        nodes: [MumboChannelNode],
        pinnedChannels: [MumboChannel] = [],
        pinnedChannelIDs: Set<String> = [],
        hiddenChannelIDs: Set<String> = [],
        activeChannelID: String? = nil,
        selectedChannelID: String? = nil,
        rootChannelID: String = "root",
        participantsByChannel: [String: [MumboParticipant]] = [:],
        onSelectChannel: @escaping (MumboChannel) -> Void,
        onJoinChannel: ((MumboChannel) -> Void)? = nil,
        onCreateSubchannel: ((MumboChannel) -> Void)? = nil,
        onCopyChannelLink: ((MumboChannel) -> Void)? = nil,
        onEditChannel: ((MumboChannel) -> Void)? = nil,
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
        movingParticipant: MumboParticipant? = nil,
        onBeginMoveParticipant: ((MumboParticipant) -> Void)? = nil,
        onCancelMoveParticipant: (() -> Void)? = nil,
        onMoveParticipantToChannel: ((MumboParticipant, MumboChannel) -> Void)? = nil,
        onToggleServerMute: ((MumboParticipant) -> Void)? = nil,
        onToggleServerDeafen: ((MumboParticipant) -> Void)? = nil,
        onTogglePrioritySpeaker: ((MumboParticipant) -> Void)? = nil,
        onKickParticipant: ((MumboParticipant) -> Void)? = nil,
        onBanParticipant: ((MumboParticipant) -> Void)? = nil,
        onResetParticipantBio: ((MumboParticipant) -> Void)? = nil,
        unreadCountsByChannel: [String: Int] = [:],
        onSendDirectMessage: ((MumboParticipant) -> Void)? = nil,
        onToggleIgnoreParticipant: ((MumboParticipant) -> Void)? = nil,
        isParticipantIgnored: ((String) -> Bool)? = nil,
        isPriorityDuckingEnabled: Bool = true,
        serverLatencyMs: Int? = nil,
        serverLatencyTier: MumboLatencyTier = .unreachable
    ) {
        self.nodes = nodes
        self.pinnedChannels = pinnedChannels
        self.pinnedChannelIDs = pinnedChannelIDs
        self.hiddenChannelIDs = hiddenChannelIDs
        self.activeChannelID = activeChannelID
        self.selectedChannelID = selectedChannelID
        self.rootChannelID = rootChannelID
        self.participantsByChannel = participantsByChannel
        self.onSelectChannel = onSelectChannel
        self.onJoinChannel = onJoinChannel
        self.onCreateSubchannel = onCreateSubchannel
        self.onCopyChannelLink = onCopyChannelLink
        self.onEditChannel = onEditChannel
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
        self.movingParticipant = movingParticipant
        self.onBeginMoveParticipant = onBeginMoveParticipant
        self.onCancelMoveParticipant = onCancelMoveParticipant
        self.onMoveParticipantToChannel = onMoveParticipantToChannel
        self.onToggleServerMute = onToggleServerMute
        self.onToggleServerDeafen = onToggleServerDeafen
        self.onTogglePrioritySpeaker = onTogglePrioritySpeaker
        self.onKickParticipant = onKickParticipant
        self.onBanParticipant = onBanParticipant
        self.onResetParticipantBio = onResetParticipantBio
        self.unreadCountsByChannel = unreadCountsByChannel
        self.onSendDirectMessage = onSendDirectMessage
        self.onToggleIgnoreParticipant = onToggleIgnoreParticipant
        self.isParticipantIgnored = isParticipantIgnored
        self.isPriorityDuckingEnabled = isPriorityDuckingEnabled
        self.serverLatencyMs = serverLatencyMs
        self.serverLatencyTier = serverLatencyTier
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MumboChannelMetrics.rowSpacing) {
                    if let serverLatencyMs {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Self.latencyTierColor(serverLatencyTier))
                                .frame(width: 6, height: 6)
                            Text("RTT \(serverLatencyMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
                        .padding(.bottom, 2)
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
                                isCollapsed: false,
                                isPinned: true,
                                isHidden: hiddenChannelIDs.contains(channel.id),
                                isRoot: channel.id == rootChannelID,
                                participants: participants,
                                deletable: deletable,
                                popoverParticipantID: $popoverParticipantID,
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
                                onShowInfo: onShowChannelInfo.map { handler in { handler(channel) } },
                                onTogglePin: onTogglePinChannel.map { handler in { handler(channel) } },
                                onToggleHide: onToggleHideChannel.map { handler in { handler(channel) } },
                                onDelete: onDeleteChannel.map { handler in { handler(channel) } },
                                onSetParticipantVolume: onSetParticipantVolume,
                                onSetParticipantLocalMuted: onSetParticipantLocalMuted,
                                onResetParticipantAudio: onResetParticipantAudio,
                                onOpenAudioMixer: onOpenAudioMixer,
                                canModerate: canModerate,
                                onBeginMoveParticipant: onBeginMoveParticipant,
                                onToggleServerMute: onToggleServerMute,
                                onToggleServerDeafen: onToggleServerDeafen,
                                onTogglePrioritySpeaker: onTogglePrioritySpeaker,
                                onKickParticipant: onKickParticipant,
                                onBanParticipant: onBanParticipant,
                                onResetParticipantBio: onResetParticipantBio,
                                unreadCount: unreadCountsByChannel[channel.id] ?? 0,
                                onSendDirectMessage: onSendDirectMessage,
                                onToggleIgnoreParticipant: onToggleIgnoreParticipant,
                                isParticipantIgnored: isParticipantIgnored,
                                isPriorityDuckingEnabled: isPriorityDuckingEnabled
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
                            isCollapsed: collapsedChannelIDs.contains(entry.node.id),
                            isPinned: pinnedChannelIDs.contains(entry.node.id),
                            isHidden: hiddenChannelIDs.contains(entry.node.id),
                            isRoot: entry.node.id == rootChannelID,
                            participants: participants,
                            deletable: deletable,
                            popoverParticipantID: $popoverParticipantID,
                            onToggleCollapse: {
                                withAnimation(.easeInOut(duration: 0.16)) {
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
                            onBeginMoveParticipant: onBeginMoveParticipant,
                            onToggleServerMute: onToggleServerMute,
                            onToggleServerDeafen: onToggleServerDeafen,
                            onTogglePrioritySpeaker: onTogglePrioritySpeaker,
                            onKickParticipant: onKickParticipant,
                            onBanParticipant: onBanParticipant,
                            onResetParticipantBio: onResetParticipantBio,
                            unreadCount: unreadCountsByChannel[entry.node.id] ?? 0,
                            onSendDirectMessage: onSendDirectMessage,
                            onToggleIgnoreParticipant: onToggleIgnoreParticipant,
                            isParticipantIgnored: isParticipantIgnored,
                            isPriorityDuckingEnabled: isPriorityDuckingEnabled
                        )
                    }
                }
                .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
                .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
                .padding(.bottom, movingParticipant == nil ? 0 : 64)
            }
            .modifier(ChannelTopScrollEdgeModifier(hasContent: !nodes.isEmpty || !pinnedChannels.isEmpty))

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
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: movingParticipant?.id)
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

private struct ChannelRowView: View {
    let node: MumboChannelNode
    let depth: Int
    let isActive: Bool
    let isSelected: Bool
    let isMoveTarget: Bool
    let isCollapsed: Bool
    let isPinned: Bool
    let isHidden: Bool
    let isRoot: Bool
    let participants: [MumboParticipant]
    let deletable: Bool
    @Binding var popoverParticipantID: String?
    let onToggleCollapse: () -> Void
    let onSelect: () -> Void
    let onJoin: () -> Void
    let onCreateSubchannel: (() -> Void)?
    let onCopyChannelLink: (() -> Void)?
    let onEdit: (() -> Void)?
    let onShowInfo: (() -> Void)?
    let onTogglePin: (() -> Void)?
    let onToggleHide: (() -> Void)?
    let onDelete: (() -> Void)?
    let onSetParticipantVolume: ((String, Double) -> Void)?
    let onSetParticipantLocalMuted: ((String, Bool) -> Void)?
    let onResetParticipantAudio: ((String) -> Void)?
    let onOpenAudioMixer: ((MumboParticipant) -> Void)?
    let canModerate: Bool
    let onBeginMoveParticipant: ((MumboParticipant) -> Void)?
    let onToggleServerMute: ((MumboParticipant) -> Void)?
    let onToggleServerDeafen: ((MumboParticipant) -> Void)?
    let onTogglePrioritySpeaker: ((MumboParticipant) -> Void)?
    let onKickParticipant: ((MumboParticipant) -> Void)?
    let onBanParticipant: ((MumboParticipant) -> Void)?
    let onResetParticipantBio: ((MumboParticipant) -> Void)?
    let unreadCount: Int
    let onSendDirectMessage: ((MumboParticipant) -> Void)?
    let onToggleIgnoreParticipant: ((MumboParticipant) -> Void)?
    let isParticipantIgnored: ((String) -> Bool)?
    let isPriorityDuckingEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Spacer().frame(width: CGFloat(depth) * MumboChannelMetrics.indentUnit)

                if !node.children.isEmpty {
                    Button(action: onToggleCollapse) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: MumboChannelMetrics.arrowSize, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .frame(width: MumboChannelMetrics.arrowWidth, height: MumboChannelMetrics.contentHeight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isCollapsed ? "Expand \(node.channel.name)" : "Collapse \(node.channel.name)")
                } else {
                    Color.clear.frame(width: MumboChannelMetrics.arrowWidth, height: MumboChannelMetrics.contentHeight)
                }

                Image(systemName: "number")
                    .font(.system(size: MumboChannelMetrics.channelIconSize, weight: .semibold))
                    .foregroundStyle(isActive ? .green : .secondary)
                    .frame(width: MumboChannelMetrics.channelIconWidth, height: MumboChannelMetrics.contentHeight)

                Text(node.channel.name)
                    .font(.system(size: MumboChannelMetrics.fontSize, weight: .medium))
                    .foregroundStyle(isActive ? .green : .primary)
                    .shadow(
                        color: isActive ? .green.opacity(0.35) : .clear,
                        radius: isActive ? 1.2 : 0,
                        x: 0,
                        y: 0
                    )
                    .lineLimit(1)

                Spacer()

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
                switch node.channel.lockState {
                case .open:
                    EmptyView()
                case .passwordProtected:
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Password required")
                        .help("Password required to join")
                case .restricted:
                    Image(systemName: "lock.slash.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.red)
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

                if unreadCount > 0 {
                    Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Color.accentColor, in: Capsule())
                        .accessibilityLabel("\(unreadCount) unread messages")
                }

                if node.channel.maxUsers > 0 {
                    Text("\(participants.count)/\(node.channel.maxUsers)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(participants.count >= node.channel.maxUsers ? .red : .secondary)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                        .background(Color.primary.opacity(0.12), in: Capsule())
                } else if !participants.isEmpty {
                    Text("\(participants.count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                        .background(Color.primary.opacity(0.12), in: Capsule())
                }
            }
            .padding(.vertical, MumboChannelMetrics.rowPaddingVertical)
            .padding(.horizontal, MumboChannelMetrics.rowPaddingHorizontal)
            .frame(minHeight: MumboChannelMetrics.contentHeight)
            .modifier(
                TintedGlassRowModifier(
                    isHighlighted: isActive || isSelected || isMoveTarget,
                    highlightColor: isMoveTarget ? .accentColor : (isActive ? .blue : .gray)
                )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isMoveTarget ? Color.accentColor.opacity(0.65) : .clear, style: StrokeStyle(lineWidth: 1.25, dash: [5, 3]))
            )
            .contentShape(Rectangle())
            .opacity(isHidden ? 0.55 : 1.0)
            .onTapGesture(count: 2, perform: onJoin)
            .onTapGesture(count: 1, perform: onSelect)
            .contextMenu {
                Button(action: onJoin) {
                    Label(isActive ? "Rejoin Channel" : "Join Channel", systemImage: "phone.connection")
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
                if let onCreateSubchannel {
                    Button(action: onCreateSubchannel) {
                        Label("Create Sub-channel", systemImage: "plus.circle")
                    }
                }
                if let onCopyChannelLink {
                    Button(action: onCopyChannelLink) {
                        Label("Copy Channel Link", systemImage: "link")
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
                    isShowingAudioPopover: Binding(
                        get: { popoverParticipantID == participant.id },
                        set: { showing in
                            if showing {
                                popoverParticipantID = participant.id
                            } else if popoverParticipantID == participant.id {
                                popoverParticipantID = nil
                            }
                        }
                    ),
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
                    onBeginMove: onBeginMoveParticipant.map { handler in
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
                    isIgnored: isParticipantIgnored?(participant.id) ?? false,
                    onSendDirectMessage: onSendDirectMessage.map { handler in
                        { handler(participant) }
                    },
                    onToggleIgnore: onToggleIgnoreParticipant.map { handler in
                        { handler(participant) }
                    },
                    isPriorityDuckingEnabled: isPriorityDuckingEnabled
                )
            }
        }
    }
}

private struct UserRowView: View {
    let participant: MumboParticipant
    let depth: Int
    @Binding var isShowingAudioPopover: Bool
    let onSetVolume: ((Double) -> Void)?
    let onSetLocalMuted: ((Bool) -> Void)?
    let onResetAudio: (() -> Void)?
    let onOpenAudioMixer: (() -> Void)?
    let canModerate: Bool
    let onBeginMove: (() -> Void)?
    let onToggleServerMute: (() -> Void)?
    let onToggleServerDeafen: (() -> Void)?
    let onTogglePrioritySpeaker: (() -> Void)?
    let onKick: (() -> Void)?
    let onBan: (() -> Void)?
    let onResetBio: (() -> Void)?
    let isIgnored: Bool
    let onSendDirectMessage: (() -> Void)?
    let onToggleIgnore: (() -> Void)?
    let isPriorityDuckingEnabled: Bool

    private var indentWidth: CGFloat {
        CGFloat(depth) * MumboChannelMetrics.indentUnit + MumboChannelMetrics.arrowWidth + 10
    }

    private var hasAudioControls: Bool {
        !participant.isSelf && (onSetVolume != nil || onSetLocalMuted != nil || onOpenAudioMixer != nil)
    }

    var body: some View {
        HStack(spacing: 6) {
            Spacer().frame(width: indentWidth)

            TalkingAvatarView(
                isTalking: participant.effectiveIsTalking
            )

            Text(participant.displayName)
                .font(.system(size: MumboChannelMetrics.fontSize, weight: participant.effectiveIsTalking ? .semibold : .medium))
                .foregroundStyle(participant.isSelf ? Color.cyan : (participant.effectiveIsTalking ? Color.green : .primary))
                .shadow(radius: participant.isSelf ? 1 : 0)
                .lineLimit(1)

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
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(participant.effectiveIsTalking ? Color.green.opacity(0.11) : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(participant.effectiveIsTalking ? Color.green.opacity(0.28) : .clear, lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.10), value: participant.effectiveIsTalking)
        .contentShape(Rectangle())
        .onTapGesture {
            if hasAudioControls {
                isShowingAudioPopover = true
            }
        }
        .popover(isPresented: $isShowingAudioPopover) {
            UserAudioSettingsPopover(
                participant: participant,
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
                        isShowingAudioPopover = false
                        handler()
                    }
                }
            )
        }
        .contextMenu {
            if !participant.isSelf, let onSendDirectMessage {
                Button {
                    onSendDirectMessage()
                } label: {
                    Label("Direct Message", systemImage: "envelope")
                }
            }
            if !participant.isSelf, let onToggleIgnore {
                Button {
                    onToggleIgnore()
                } label: {
                    Label(
                        isIgnored ? "Unignore Messages" : "Ignore Messages",
                        systemImage: isIgnored ? "eye" : "eye.slash"
                    )
                }
            }
            if hasAudioControls {
                Button {
                    onSetLocalMuted?(!participant.isLocalMuted)
                } label: {
                    Label(
                        participant.isLocalMuted ? "Unmute Locally" : "Local Mute",
                        systemImage: participant.isLocalMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                    )
                }
                Button {
                    isShowingAudioPopover = true
                } label: {
                    Label("Audio Settings…", systemImage: "slider.horizontal.3")
                }
            }
            if canModerate {
                if hasAudioControls {
                    Divider()
                }
                if !participant.isSelf, let onBeginMove {
                    Button(action: onBeginMove) {
                        Label("Move to Channel…", systemImage: "arrow.right.arrow.left")
                    }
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

private struct TalkingAvatarView: View {
    let isTalking: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(isTalking ? Color.green.opacity(0.22) : .clear)
            Circle()
                .strokeBorder(isTalking ? Color.green : .clear, lineWidth: 1.75)
            Image(systemName: "person.fill")
                .font(.system(size: MumboChannelMetrics.iconSize))
                .foregroundStyle(isTalking ? Color.green : .gray)
        }
        .shadow(color: isTalking ? Color.green.opacity(0.72) : .clear, radius: isTalking ? 5 : 0)
        .frame(width: MumboChannelMetrics.contentHeight, height: MumboChannelMetrics.contentHeight, alignment: .center)
        .animation(.easeOut(duration: 0.10), value: isTalking)
    }
}

private struct UserAudioSettingsPopover: View {
    let participant: MumboParticipant
    let isPriorityDuckingEnabled: Bool
    let onSetVolume: (Double) -> Void
    let onSetLocalMuted: (Bool) -> Void
    let onResetAudio: () -> Void
    let onOpenAudioMixer: (() -> Void)?

    @State private var volume: Double
    @State private var isLocalMuted: Bool

    init(
        participant: MumboParticipant,
        isPriorityDuckingEnabled: Bool = true,
        onSetVolume: @escaping (Double) -> Void,
        onSetLocalMuted: @escaping (Bool) -> Void,
        onResetAudio: @escaping () -> Void = {},
        onOpenAudioMixer: (() -> Void)? = nil
    ) {
        self.participant = participant
        self.isPriorityDuckingEnabled = isPriorityDuckingEnabled
        self.onSetVolume = onSetVolume
        self.onSetLocalMuted = onSetLocalMuted
        self.onResetAudio = onResetAudio
        self.onOpenAudioMixer = onOpenAudioMixer
        _volume = State(initialValue: ParticipantAudioPreference.clampVolume(participant.localVolume))
        _isLocalMuted = State(initialValue: participant.isLocalMuted)
    }

    private var isUnitySnapped: Bool {
        ParticipantAudioPreference.isSnappedToUnity(volume)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "person.fill")
                    .foregroundStyle(Color.accentColor)
                Text(participant.displayName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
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
                            let snapped = ParticipantAudioPreference.snapVolume(rawValue)
                            volume = snapped
                            onSetVolume(snapped)
                        }
                    ),
                    in: ParticipantAudioPreference.volumeRange,
                    step: 0.01
                )
            }

            Toggle("Local Mute", isOn: $isLocalMuted)
                .onChange(of: isLocalMuted) { _, muted in
                    onSetLocalMuted(muted)
                }

            if participant.isPrioritySpeaker {
                Text("Priority Speaker — locally muting prevents ducking other participants.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if isPriorityDuckingEnabled {
                Text("Ducking active when a Priority Speaker speaks in this channel.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if let onOpenAudioMixer {
                VStack(alignment: .leading, spacing: 4) {
                    Button(action: onOpenAudioMixer) {
                        Label("Open Audio Plugin Mixer", systemImage: "slider.horizontal.3")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Text("Per-user remote AU DSP tracks are not yet available; opens the main mixer.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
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
