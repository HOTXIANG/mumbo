import MumboCore
import SwiftUI

/// Design tokens for the Apple-First `LiveStageView` benchmark archived under `docs/ui-reference/live-stage-whip/`.
public enum LiveStageVisualTokens {
    public static let stageCornerRadius: CGFloat = 14
    public static let cardCornerRadius: CGFloat = 12
    public static let thumbnailCornerRadius: CGFloat = 10
    public static let pillCornerRadius: CGFloat = 999
    public static let outerPadding: CGFloat = 12
    public static let controlSpacing: CGFloat = 8
    public static let inlinePlayerHeight: CGFloat = 240
    public static let theatrePlayerHeight: CGFloat = 400
    public static let pipWidth: CGFloat = 280
    public static let pipHeight: CGFloat = 158
    public static let thumbnailWidth: CGFloat = 144
    public static let thumbnailHeight: CGFloat = 81
    public static let statsHUDCornerRadius: CGFloat = 10
    public static let liveRedColor = Color(red: 0.92, green: 0.22, blue: 0.27)
}

/// Compact semantic `LIVE` capsule badge rendered inside `ChannelTreeView` rows.
public struct LiveStreamChannelBadge: View {
    public let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(count: Int) {
        self.count = count
    }

    public var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(.white)
                .frame(width: 5, height: 5)
            Text(count > 1 ? "LIVE \(count)" : "LIVE")
                .font(.system(size: 9, weight: .bold))
                .tracking(0.3)
                .lineLimit(1)
                .contentTransition(.numericText())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(LiveStageVisualTokens.liveRedColor, in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: count)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count == 1 ? "1 live stream active" : "\(count) live streams active")
    }
}

/// Compact static-chrome capsule badge indicating split Live-Stream node routing
/// (e.g., `Stream · eu-west`). Uses flat tinted surfaces + hairline border to stay scroll-safe.
public struct SplitNodeRoutingBadge: View {
    public let label: String
    public var isError: Bool

    public init(label: String, isError: Bool = false) {
        self.label = label
        self.isError = isError
    }

    public var body: some View {
        let tint: Color = isError ? .orange : .blue
        HStack(spacing: 4) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "arrow.triangle.branch")
                .font(.system(size: 9, weight: .semibold))
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isError ? "\(label), connection issue" : "Split stream routing: \(label)")
    }
}

/// Apple-HIG Liquid Glass dual-track video stage combining Track 1 (direct screen share)
/// and Track 2 (WHIP low-latency ingest) with on-demand watch cards, per-stream audio
/// volume/mute, layout modes (Inline / Theatre / Fullscreen / PiP), and toggleable QoS HUD.
public struct LiveStageView: View {
    public let channelName: String
    public let liveStreams: [LiveStream]
    public let remoteVideoTracks: [RemoteVideoTrackInfo]
    public let watchedTrackIDs: Set<String>
    public let focusedTrackID: String?
    public let layoutMode: LiveStageLayoutMode
    public let maxConcurrentStreams: Int
    public let streamVolumes: [String: Double]
    public let mutedTrackIDs: Set<String>
    public let videoViewProvider: any LiveVideoViewProviding
    public let qosSnapshotProvider: (String) -> VideoQoSSnapshot?
    public let canGoLive: Bool
    public let splitNodeBadgeLabel: String?
    public let splitStreamErrorMessage: String?
    public let onWatchTrack: (String) -> Void
    public let onStopWatchingTrack: (String) -> Void
    public let onFocusTrack: (String) -> Void
    public let onSetStreamVolume: (String, Double) -> Void
    public let onToggleStreamMute: (String) -> Void
    public let onChangeLayoutMode: (LiveStageLayoutMode) -> Void
    public let onOpenGoLive: (() -> Void)?
    public let onRetrySplitStream: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var showStatsHUD: Bool = false
    @State private var isFullscreenPresented: Bool = false
    @State private var isVideoRendering: Bool = false

    public init(
        channelName: String,
        liveStreams: [LiveStream],
        remoteVideoTracks: [RemoteVideoTrackInfo],
        watchedTrackIDs: Set<String>,
        focusedTrackID: String?,
        layoutMode: LiveStageLayoutMode,
        maxConcurrentStreams: Int = 2,
        streamVolumes: [String: Double] = [:],
        mutedTrackIDs: Set<String> = [],
        initialShowStatsHUD: Bool = false,
        videoViewProvider: (any LiveVideoViewProviding)? = nil,
        qosSnapshotProvider: @escaping (String) -> VideoQoSSnapshot? = { _ in nil },
        canGoLive: Bool = true,
        splitNodeBadgeLabel: String? = nil,
        splitStreamErrorMessage: String? = nil,
        onWatchTrack: @escaping (String) -> Void = { _ in },
        onStopWatchingTrack: @escaping (String) -> Void = { _ in },
        onFocusTrack: @escaping (String) -> Void = { _ in },
        onSetStreamVolume: @escaping (String, Double) -> Void = { _, _ in },
        onToggleStreamMute: @escaping (String) -> Void = { _ in },
        onChangeLayoutMode: @escaping (LiveStageLayoutMode) -> Void = { _ in },
        onOpenGoLive: (() -> Void)? = nil,
        onRetrySplitStream: (() -> Void)? = nil
    ) {
        self.channelName = channelName
        self.liveStreams = liveStreams
        self.remoteVideoTracks = remoteVideoTracks
        self.watchedTrackIDs = watchedTrackIDs
        self.focusedTrackID = focusedTrackID
        self.layoutMode = layoutMode
        self.maxConcurrentStreams = max(1, maxConcurrentStreams)
        self.streamVolumes = streamVolumes
        self.mutedTrackIDs = mutedTrackIDs
        self._showStatsHUD = State(initialValue: initialShowStatsHUD)
        self.videoViewProvider = videoViewProvider ?? OfflinePlaceholderVideoViewProvider()
        self.qosSnapshotProvider = qosSnapshotProvider
        self.canGoLive = canGoLive
        self.splitNodeBadgeLabel = splitNodeBadgeLabel
        self.splitStreamErrorMessage = splitStreamErrorMessage
        self.onWatchTrack = onWatchTrack
        self.onStopWatchingTrack = onStopWatchingTrack
        self.onFocusTrack = onFocusTrack
        self.onSetStreamVolume = onSetStreamVolume
        self.onToggleStreamMute = onToggleStreamMute
        self.onChangeLayoutMode = onChangeLayoutMode
        self.onOpenGoLive = onOpenGoLive
        self.onRetrySplitStream = onRetrySplitStream
    }

    /// Unified display items merging LiveKit remote tracks with server-reported `LiveStream` metadata.
    public struct StageItem: Identifiable, Equatable, Sendable {
        public let id: String
        public let trackID: String?
        public let displayName: String
        public let subtitle: String
        public let kind: LiveStreamKind
        public let status: LiveStreamStatus
        public let resolutionBadge: String?
        public let hasAudio: Bool
        public let isSubscribed: Bool
    }

    public var stageItems: [StageItem] {
        var items: [StageItem] = []
        var matchedStreamIDs: Set<String> = []

        for track in remoteVideoTracks {
            let matchedStream = liveStreams.first { stream in
                (stream.trackSID != nil && stream.trackSID == track.id) ||
                    stream.participantIdentity == track.participantID
            }
            if let matchedStream {
                matchedStreamIDs.insert(matchedStream.streamID)
            }
            let kind: LiveStreamKind = {
                if let matchedStream {
                    return matchedStream.source == .whip ? .whipIngress : .screenShare
                }
                return track.resolvedStreamKind
            }()
            let isSubscribed = watchedTrackIDs.contains(track.id) || track.isSubscribed
            items.append(
                StageItem(
                    id: track.id,
                    trackID: track.id,
                    displayName: matchedStream?.displayTitle ?? track.participantID,
                    subtitle: kind.displayName,
                    kind: kind,
                    status: matchedStream?.status ?? .live,
                    resolutionBadge: track.resolutionBadge ?? matchedStream?.preset?.shortLabel,
                    hasAudio: track.hasAudioTrack || (matchedStream?.hasAudio ?? false),
                    isSubscribed: isSubscribed
                )
            )
        }

        for stream in liveStreams where stream.isActive && !matchedStreamIDs.contains(stream.streamID) {
            let kind: LiveStreamKind = stream.source == .whip ? .whipIngress : .screenShare
            let isSub = stream.trackSID.map { watchedTrackIDs.contains($0) } ?? false
            items.append(
                StageItem(
                    id: stream.streamID,
                    trackID: stream.trackSID,
                    displayName: stream.displayTitle,
                    subtitle: stream.status == .pending ? "Waiting for signal" : kind.displayName,
                    kind: kind,
                    status: stream.status,
                    resolutionBadge: stream.preset?.shortLabel,
                    hasAudio: stream.hasAudio,
                    isSubscribed: isSub
                )
            )
        }

        return items
    }

    private var activeFocusedItem: StageItem? {
        let watched = stageItems.filter { $0.isSubscribed && $0.trackID != nil }
        if let focusedTrackID, let match = watched.first(where: { $0.trackID == focusedTrackID }) {
            return match
        }
        return watched.first
    }

    public var body: some View {
        let items = stageItems
        let hasSplitError = (splitStreamErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        if !items.isEmpty || hasSplitError {
            VStack(spacing: 8) {
                if let errorText = splitStreamErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !errorText.isEmpty {
                    splitStreamErrorBanner(message: errorText)
                        .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                }
                if !items.isEmpty {
                    Group {
                        if layoutMode == .pip, let focused = activeFocusedItem {
                            pipFloatingCard(item: focused)
                        } else if let focused = activeFocusedItem {
                            activeStageContainer(focused: focused, allItems: items)
                        } else {
                            onDemandWatchShelf(items: items)
                        }
                    }
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                }
            }
            .padding(.horizontal, LiveStageVisualTokens.outerPadding)
            .padding(.vertical, 8)
            .animation(MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: layoutMode)
            .animation(MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: hasSplitError)
            .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: focusedTrackID)
            #if os(macOS)
            .sheet(isPresented: $isFullscreenPresented) {
                if let focused = activeFocusedItem {
                    fullscreenOverlayView(item: focused, allItems: items)
                        .frame(minWidth: 960, minHeight: 560)
                }
            }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferenceSetLiveStageStatsHUD)) { notification in
                guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1",
                      let enabled = notification.object as? Bool else {
                    return
                }
                showStatsHUD = enabled
            }
            #endif
            #else
            .fullScreenCover(isPresented: $isFullscreenPresented) {
                if let focused = activeFocusedItem {
                    fullscreenOverlayView(item: focused, allItems: items)
                }
            }
            #endif
        }
    }

    private func splitStreamErrorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Live-Stream node unavailable")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let badge = splitNodeBadgeLabel {
                        SplitNodeRoutingBadge(label: badge, isError: true)
                    }
                }
                Text("Voice remains connected. \(message)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if let onRetrySplitStream {
                Button("Retry") {
                    onRetrySplitStream()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                .accessibilityLabel("Retry Live-Stream node connection")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: LiveStageVisualTokens.cardCornerRadius, style: .continuous))
        .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10), in: RoundedRectangle(cornerRadius: LiveStageVisualTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LiveStageVisualTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - On-Demand Watch Cards (Default: zero auto-subscribe)

    private func onDemandWatchShelf(items: [StageItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LiveStreamChannelBadge(count: items.count)
                Text("\(items.count) live in \(channelName)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if let badge = splitNodeBadgeLabel {
                    SplitNodeRoutingBadge(label: badge)
                }
                Spacer()
                Text("On-demand · click Watch to subscribe")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(items) { item in
                        onDemandWatchCard(item: item)
                    }
                }
            }
            .mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft, hasContent: !items.isEmpty)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: LiveStageVisualTokens.stageCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LiveStageVisualTokens.stageCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
        )
    }

    private func onDemandWatchCard(item: StageItem) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: item.kind == .whipIngress
                                ? [Color.purple.opacity(0.28), Color.blue.opacity(0.22)]
                                : [Color.blue.opacity(0.24), Color.teal.opacity(0.18)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: item.kind.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .frame(width: 44, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(item.kind.displayName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    if let badge = item.resolutionBadge {
                        Text("· \(badge)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if item.status == .pending {
                        Text("· Pending")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            if let trackID = item.trackID {
                Button("Watch") {
                    onWatchTrack(trackID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel("Watch \(item.displayName)")
            } else {
                Text("Waiting")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04), in: RoundedRectangle(cornerRadius: LiveStageVisualTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LiveStageVisualTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Active Stage Player

    private func activeStageContainer(focused: StageItem, allItems: [StageItem]) -> some View {
        let playerHeight = (layoutMode == .theatre)
            ? LiveStageVisualTokens.theatrePlayerHeight
            : LiveStageVisualTokens.inlinePlayerHeight
        let trackID = focused.trackID ?? focused.id
        let qos = qosSnapshotProvider(trackID)
        let otherItems = allItems.filter { $0.id != focused.id }

        return VStack(spacing: 8) {
            ZStack {
                videoViewProvider.makeVideoView(
                    trackID: trackID,
                    layoutMode: .fit,
                    isRendering: $isVideoRendering
                )
                .frame(maxWidth: .infinity)
                .frame(height: playerHeight)
                .clipShape(RoundedRectangle(cornerRadius: LiveStageVisualTokens.stageCornerRadius, style: .continuous))

                VStack {
                    HStack(spacing: 8) {
                        stageHeaderPill(item: focused)
                        Spacer()
                        stageModeControls(trackID: trackID)
                    }
                    .padding(10)

                    Spacer()

                    HStack(alignment: .bottom, spacing: 10) {
                        if showStatsHUD {
                            statsHUDOverlay(qos: qos)
                        }
                        Spacer()
                        if focused.hasAudio {
                            streamAudioControlPill(trackID: trackID, label: focused.displayName)
                        }
                    }
                    .padding(10)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: playerHeight)
            .clipShape(RoundedRectangle(cornerRadius: LiveStageVisualTokens.stageCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LiveStageVisualTokens.stageCornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.22), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 14, x: 0, y: 6)

            if !otherItems.isEmpty {
                HStack(spacing: 8) {
                    ForEach(otherItems.prefix(max(1, maxConcurrentStreams))) { item in
                        thumbnailSwitcherCard(item: item)
                    }
                    Spacer()
                }
            }
        }
    }

    private func stageHeaderPill(item: StageItem) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(LiveStageVisualTokens.liveRedColor)
                .frame(width: 7, height: 7)
            Text(item.kind.displayName.uppercased())
                .font(.system(size: 10, weight: .bold))
                .tracking(0.3)
            Text(item.displayName)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            if let badge = item.resolutionBadge {
                Text(badge)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
            }
            if let splitBadge = splitNodeBadgeLabel {
                Text(splitBadge)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.18), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.45), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.kind.displayName) live stream from \(item.displayName)")
    }

    private func stageModeControls(trackID: String) -> some View {
        HStack(spacing: 4) {
            Button {
                showStatsHUD.toggle()
            } label: {
                Image(systemName: showStatsHUD ? "gauge.with.dots.needle.67percent" : "info.circle")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(showStatsHUD ? .cyan : .white)
            .help("Toggle video QoS stats")
            .accessibilityLabel(showStatsHUD ? "Hide stream stats" : "Show stream stats")

            Button {
                onChangeLayoutMode(layoutMode == .theatre ? .inline : .theatre)
            } label: {
                Image(systemName: layoutMode == .theatre ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help(layoutMode == .theatre ? "Exit Theatre Mode" : "Theatre Mode")
            .accessibilityLabel(layoutMode == .theatre ? "Exit Theatre Mode" : "Enter Theatre Mode")

            Button {
                onChangeLayoutMode(.pip)
            } label: {
                Image(systemName: "pip.enter")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help("Picture in Picture")
            .accessibilityLabel("Enter Picture in Picture")

            Button {
                isFullscreenPresented = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help("Fullscreen")
            .accessibilityLabel("Open Fullscreen")

            Button {
                onStopWatchingTrack(trackID)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.9))
            .help("Stop Watching")
            .accessibilityLabel("Stop watching stream")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.45), in: Capsule())
    }

    private func streamAudioControlPill(trackID: String, label: String) -> some View {
        let isMuted = mutedTrackIDs.contains(trackID)
        let volume = streamVolumes[trackID] ?? 1.0
        let binding = Binding<Double>(
            get: { isMuted ? 0.0 : volume },
            set: { newVal in onSetStreamVolume(trackID, newVal) }
        )

        return HStack(spacing: 6) {
            Button {
                onToggleStreamMute(trackID)
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isMuted ? .red : .white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isMuted ? "Unmute stream audio for \(label)" : "Mute stream audio for \(label)")

            Slider(value: binding, in: 0.0...2.0)
                .frame(width: 84)
                .tint(.white)
                .accessibilityLabel("Stream volume for \(label)")
                .accessibilityValue("\(Int((isMuted ? 0.0 : volume) * 100)) percent")

            Text("\(Int(((isMuted ? 0.0 : volume) * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.48), in: Capsule())
    }

    private func statsHUDOverlay(qos: VideoQoSSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("STREAM STATS")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(.white.opacity(0.68))
                if let codec = qos?.codec {
                    Text(codec.uppercased())
                        .font(.system(size: 9, weight: .semibold).monospaced())
                        .foregroundStyle(.cyan)
                }
            }
            if let qos {
                HStack(spacing: 10) {
                    if let res = qos.resolutionText {
                        statItem("RES", res)
                    }
                    if let fps = qos.fps {
                        statItem("FPS", String(format: "%.0f", fps))
                    }
                    if let br = qos.formattedBitrate {
                        statItem("BITRATE", br)
                    }
                }
                HStack(spacing: 10) {
                    if let loss = qos.packetLossRatio {
                        statItem("LOSS", String(format: "%.1f%%", loss * 100.0))
                    }
                    if let jitter = qos.jitterMs {
                        statItem("JITTER", String(format: "%.1f ms", jitter))
                    }
                    if let rtt = qos.rttMs {
                        statItem("RTT", String(format: "%.0f ms", rtt))
                    }
                    if let layer = qos.simulcastLayer {
                        statItem("LAYER", layer)
                    }
                }
            } else {
                Text("Gathering aggregated RTP metrics…")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.66), in: RoundedRectangle(cornerRadius: LiveStageVisualTokens.statsHUDCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LiveStageVisualTokens.statsHUDCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Video quality statistics")
    }

    private func statItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
        }
    }

    private func thumbnailSwitcherCard(item: StageItem) -> some View {
        Button {
            if let trackID = item.trackID {
                if item.isSubscribed {
                    onFocusTrack(trackID)
                } else {
                    onWatchTrack(trackID)
                }
            }
        } label: {
            ZStack(alignment: .bottomLeading) {
                if item.isSubscribed, let trackID = item.trackID {
                    videoViewProvider.makeVideoView(
                        trackID: trackID,
                        layoutMode: .fill,
                        isRendering: nil
                    )
                    .frame(width: LiveStageVisualTokens.thumbnailWidth, height: LiveStageVisualTokens.thumbnailHeight)
                    .clipShape(RoundedRectangle(cornerRadius: LiveStageVisualTokens.thumbnailCornerRadius, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: LiveStageVisualTokens.thumbnailCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        .frame(width: LiveStageVisualTokens.thumbnailWidth, height: LiveStageVisualTokens.thumbnailHeight)
                        .overlay {
                            VStack(spacing: 3) {
                                Image(systemName: item.kind.symbolName)
                                    .font(.caption)
                                Text(item.trackID == nil ? "Pending" : "Watch")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                        }
                }

                HStack(spacing: 4) {
                    Text(item.kind.displayName)
                        .font(.system(size: 9, weight: .bold))
                    Text(item.displayName)
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.62), in: Capsule())
                .padding(5)
            }
            .overlay(
                RoundedRectangle(cornerRadius: LiveStageVisualTokens.thumbnailCornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Switch stage to \(item.displayName)")
    }

    // MARK: - PiP Floating Mini Card

    private func pipFloatingCard(item: StageItem) -> some View {
        let trackID = item.trackID ?? item.id
        return HStack {
            Spacer()
            ZStack(alignment: .topTrailing) {
                videoViewProvider.makeVideoView(
                    trackID: trackID,
                    layoutMode: .fit,
                    isRendering: $isVideoRendering
                )
                .frame(width: LiveStageVisualTokens.pipWidth, height: LiveStageVisualTokens.pipHeight)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 4) {
                    Button {
                        onChangeLayoutMode(.inline)
                    } label: {
                        Image(systemName: "pip.exit")
                            .font(.caption2.weight(.bold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Restore inline stage")

                    Button {
                        onStopWatchingTrack(trackID)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Close mini player")
                }
                .padding(4)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(6)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.32), radius: 12, x: 0, y: 6)
        }
    }

    // MARK: - Fullscreen Overlay

    private func fullscreenOverlayView(item: StageItem, allItems: [StageItem]) -> some View {
        let trackID = item.trackID ?? item.id
        let qos = qosSnapshotProvider(trackID)

        return ZStack {
            Color.black.ignoresSafeArea()
            videoViewProvider.makeVideoView(
                trackID: trackID,
                layoutMode: .fit,
                isRendering: $isVideoRendering
            )
            .ignoresSafeArea()

            VStack {
                HStack {
                    stageHeaderPill(item: item)
                    Spacer()
                    Button {
                        showStatsHUD.toggle()
                    } label: {
                        Label("Stats", systemImage: "gauge.with.dots.needle.67percent")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    Button("Done") {
                        isFullscreenPresented = false
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Exit fullscreen")
                }
                .padding(16)

                Spacer()

                HStack(alignment: .bottom) {
                    if showStatsHUD {
                        statsHUDOverlay(qos: qos)
                    }
                    Spacer()
                    if item.hasAudio {
                        streamAudioControlPill(trackID: trackID, label: item.displayName)
                    }
                }
                .padding(16)
            }
        }
    }
}
