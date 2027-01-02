import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

private struct MumboPresetDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Decomposed DAW Audio Plugin Mixer view aligned with the 4-track NeoMumble layout:
/// `IN` (Input), `MON` (Sidetone), `M1` (Master Bus 1), and `M2` (Master Bus 2),
/// with cycle-safe Track Sends, variable insert slots (default 8, max 100),
/// live VU metering, Safe Mode recovery banner, JSON preset import/export,
/// and one-click `Restore Previous Chain` undo.
public struct AudioPluginMixerView: View {
    @ObservedObject var rackManager: AudioPluginRackManager
    @ObservedObject var store: MumboSessionStore
    public let backTitle: String
    public let showsBackButton: Bool
    public let onBack: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedTrack: MumboTrackKey = .input
    @State private var meterSnapshot: MumboAudioRackMeterSnapshot = .empty
    @State private var audioMode: MumboAudioSessionCategoryMode = .idleAmbient
    @State private var isMixerVisible = false
    #if os(macOS)
    @State private var hostingWindowBox = MumboWeakWindowBox()
    #endif
    @State private var permissionErrorMessage: String?
    @State private var showingPicker = false
    @State private var editingPlugin: MumboTrackPlugin?
    @State private var showingSavePresetAlert = false
    @State private var newPresetName: String = ""
    @State private var exportDocument: MumboPresetDocument?
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var statusMessage: String?
    @State private var categoryOverridePlugin: MumboTrackPlugin?
    @State private var customCategoryName: String = ""
    @State private var mixerContainerWidth: CGFloat = 0

    public init(
        rackManager: AudioPluginRackManager,
        store: MumboSessionStore,
        backTitle: String = "Channels",
        showsBackButton: Bool = true,
        initialTrack: MumboTrackKey = .input,
        onBack: (() -> Void)? = nil
    ) {
        self.rackManager = rackManager
        self.store = store
        self.backTitle = backTitle
        self.showsBackButton = showsBackButton
        self.onBack = onBack
        _selectedTrack = State(initialValue: initialTrack)
    }

    private var trackKey: String { selectedTrack.rawKey }
    private var slots: [MumboTrackPlugin] { rackManager.plugins(for: trackKey) }
    private var slotCount: Int { rackManager.slotCount(for: trackKey) }
    private var canRestorePrevious: Bool { rackManager.canRestorePreviousChain(for: trackKey) }

    /// Remote participants in the active voice channel (plus any persisted remote-user plugin keys).
    private var remoteUserTracks: [(track: MumboTrackKey, identity: String, displayName: String)] {
        var displayByID: [String: String] = [:]
        for participant in store.liveParticipants where !participant.isSelf {
            displayByID[participant.id] = participant.displayName
        }
        if displayByID.isEmpty, let activeID = store.activeChannelID,
           let channelUsers = store.participantsByChannel[activeID] {
            for participant in channelUsers where !participant.isSelf {
                displayByID[participant.id] = participant.displayName
            }
        }
        for rawKey in rackManager.pluginChainByTrack.keys {
            if case let .remoteUser(identity) = MumboTrackKey(rawKey: rawKey),
               !(rackManager.pluginChainByTrack[rawKey]?.isEmpty ?? true),
               displayByID[identity] == nil {
                displayByID[identity] = identity
            }
        }
        return displayByID
            .sorted { lhs, rhs in
                let cmp = lhs.value.localizedCaseInsensitiveCompare(rhs.value)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.key < rhs.key
            }
            .map { (track: .remoteUser(identity: $0.key), identity: $0.key, displayName: $0.value) }
    }

    private var activeChannelIsE2EE: Bool {
        if let activeID = store.activeChannelID,
           let channel = store.channels.first(where: { $0.id == activeID }),
           channel.isE2EEEnabled {
            return true
        }
        return store.e2eeStatus.enabled
    }

    private func remoteControlState(for identity: String) -> MumboPerUserAudioMixControlState {
        MumboPerUserAudioMixControlState.resolve(
            participantID: identity,
            status: store.downlinkAudioStatus,
            userPreferredMode: store.preferences.downlinkAudioMode,
            isConnectedToServer: store.serverInfo != nil,
            serverSupportsAudioMix: store.serverInfo?.supportsServerAudioMix ?? false,
            isE2EEChannel: activeChannelIsE2EE,
            isManuallySplit: store.isParticipantManuallySplit(identity),
            hasEnabledPlugins: rackManager.enabledRemotePluginIdentities.contains(identity)
        )
    }

    private func remoteTrackDisplayName(for identity: String) -> String {
        if let match = remoteUserTracks.first(where: { $0.identity == identity }) {
            return match.displayName
        }
        return identity
    }

    /// Returns `true` when the currently selected track is a remote user who is still inside
    /// `Server Mix` (not split out locally), so plugin processing UI never implies audible effect.
    private var isSelectedRemoteTrackInServerMix: Bool {
        guard case let .remoteUser(identity) = selectedTrack else { return false }
        let state = remoteControlState(for: identity)
        return state.badgeKind == .serverMix
    }

    public var body: some View {
        Group {
            #if os(macOS)
            if !showsBackButton {
                macMixerSplitView
            } else {
                legacyResponsiveLayout
            }
            #else
            legacyResponsiveLayout
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showingPicker) {
            AudioPluginPickerSheet(rackManager: rackManager, trackKey: trackKey) { discovered in
                Task { await rackManager.addPlugin(discovered, to: trackKey) }
            }
        }
        .sheet(item: $editingPlugin) { plugin in
            AudioPluginParameterSheet(rackManager: rackManager, plugin: plugin, trackKey: trackKey)
        }
        .alert("Save Chain Preset", isPresented: $showingSavePresetAlert) {
            TextField("Preset Name", text: $newPresetName)
            Button("Save") {
                rackManager.savePreset(name: newPresetName, from: trackKey)
                newPresetName = ""
                statusMessage = "Preset saved."
            }
            Button("Cancel", role: .cancel) {
                newPresetName = ""
            }
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "\(selectedTrack.rawKey)-chain-preset.json"
        ) { result in
            if case let .failure(error) = result {
                statusMessage = "Export failed: \(error.localizedDescription)"
            } else {
                statusMessage = "Preset exported."
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json]
        ) { result in
            handleImport(result)
        }
        .alert(
            "Custom Category",
            isPresented: Binding(
                get: { categoryOverridePlugin != nil },
                set: { if !$0 { categoryOverridePlugin = nil } }
            ),
            presenting: categoryOverridePlugin
        ) { plugin in
            TextField("Category Name", text: $customCategoryName)
            Button("Save") {
                rackManager.setCategoryOverride(customCategoryName, for: plugin.identifier)
                statusMessage = "Updated category for \"\(plugin.name)\"."
                customCategoryName = ""
                categoryOverridePlugin = nil
            }
            Button("Cancel", role: .cancel) {
                customCategoryName = ""
                categoryOverridePlugin = nil
            }
        } message: { plugin in
            Text("Assign a custom category for \"\(plugin.name)\".")
        }
        .task {
            meterSnapshot = store.voiceTransport.rackMeterSnapshot
            audioMode = store.audioSessionCoordinator.currentMode
            if rackManager.discoveredPlugins.isEmpty {
                rackManager.discoverPlugins()
            }
            while !Task.isCancelled {
                meterSnapshot = store.voiceTransport.rackMeterSnapshot
                audioMode = store.audioSessionCoordinator.currentMode
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mumboSelectAudioMixerTrack)) { notification in
            if let track = notification.object as? MumboTrackKey {
                selectedTrack = track
            } else if let rawKey = notification.object as? String,
                      let parsed = MumboTrackKey(rawKey: rawKey) {
                selectedTrack = parsed
            }
        }
        .onAppear {
            isMixerVisible = true
            store.bindRemotePluginObserver(rackManager)
            meterSnapshot = store.voiceTransport.rackMeterSnapshot
            audioMode = store.audioSessionCoordinator.currentMode
            activateMixerLease()
        }
        .onDisappear {
            isMixerVisible = false
            store.releaseAudioLease(.audioMixer)
        }
        #if os(macOS)
        .background(
            MumboMixerWindowObserver(windowBox: hostingWindowBox)
        )
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let closingWindow = notification.object as? NSWindow,
                  let hostingWindow = hostingWindowBox.window,
                  closingWindow === hostingWindow else {
                return
            }
            isMixerVisible = false
            store.releaseAudioLease(.audioMixer)
        }
        #endif
    }

    private var legacyResponsiveLayout: some View {
        VStack(spacing: 0) {
            standaloneHeader
            Divider()

            if let permissionErrorMessage {
                permissionBanner(message: permissionErrorMessage)
            }

            if #available(iOS 18.0, macOS 15.0, *) {
                mixerResponsiveContent(isWide: mixerContainerWidth >= 680)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { newWidth in
                        if abs(mixerContainerWidth - newWidth) > 1 {
                            mixerContainerWidth = newWidth
                        }
                    }
            } else {
                GeometryReader { proxy in
                    mixerResponsiveContent(isWide: proxy.size.width >= 680)
                }
            }
        }
        .background(Color.secondarySystemBackground)
    }

    #if os(macOS)
    private var macMixerSplitView: some View {
        NavigationSplitView {
            macTrackSidebar
                .navigationTitle("")
                .navigationSplitViewColumnWidth(min: 204, ideal: 236, max: 300)
        } detail: {
            macDetailContent
                .navigationTitle("")
                .toolbar {
                    macDetailTitleToolbarItem
                    macFlexibleToolbarSpacer
                }
                .modifier(MixerMacToolbarBackgroundModifier())
        }
    }

    private var macTrackSidebar: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(MumboTrackKey.fixedTracks, id: \.rawKey) { track in
                    trackSidebarRow(track)
                }

                if !remoteUserTracks.isEmpty {
                    Divider()
                        .padding(.vertical, 4)
                    Text(MumboAudioMixLocalization.l10n("Remote Users"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                    ForEach(remoteUserTracks, id: \.track.rawKey) { item in
                        trackSidebarRow(item.track, displayNameOverride: item.displayName)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollIndicators(.hidden)
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Text("Buffer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(meterSnapshot.bufferFrames)f · \(meterSnapshot.sampleRateHz / 1000) kHz")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var macDetailContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let permissionErrorMessage {
                    permissionBanner(message: permissionErrorMessage)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if rackManager.isSafeModeActive {
                    safeModeBanner
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if case let .remoteUser(identity) = selectedTrack {
                    MumboRemoteTrackMixHeaderCard(
                        displayName: remoteTrackDisplayName(for: identity),
                        controlState: remoteControlState(for: identity),
                        onSetManualSplit: { split in
                            store.setParticipantManualSplit(id: identity, split: split)
                        },
                        onSwitchToServerMixed: {
                            store.setDownlinkAudioMode(.mixed)
                        }
                    )
                }
                trackSendsCard
                meterStrip
                pluginChainCard
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                presetBar
            }
        }
    }

    private var selectedTrackDisplayTitle: String {
        if case let .remoteUser(identity) = selectedTrack {
            return remoteTrackDisplayName(for: identity)
        }
        return selectedTrack.displayTitle
    }

    @ToolbarContentBuilder
    private var macDetailTitleToolbarItem: some ToolbarContent {
        let titleContent = HStack(spacing: 8) {
            Text(selectedTrackDisplayTitle)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 5) {
                Circle()
                    .fill(audioModeDotColor)
                    .frame(width: 7, height: 7)
                Text(audioModeLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if audioMode == .localMonitor {
                    Text("· Zero network uplink")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)

        #if compiler(>=6.2)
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
        #else
        ToolbarItem(placement: .navigation) {
            titleContent
        }
        #endif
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

    // MARK: - Standalone Page Header & Permission Guidance

    private var audioModeLabel: String {
        switch audioMode {
        case .localMonitor: return "Local Monitor"
        case .activeVoiceCall: return "In Call"
        case .idleAmbient: return "Mic Idle"
        }
    }

    private var audioModeDotColor: Color {
        switch audioMode {
        case .localMonitor, .activeVoiceCall: return .green
        case .idleAmbient: return .secondary
        }
    }

    private var standaloneHeader: some View {
        HStack(spacing: 12) {
            if showsBackButton {
                Button {
                    InteractionFeedback.action()
                    if let onBack {
                        onBack()
                    } else {
                        dismiss()
                    }
                } label: {
                    Label(backTitle, systemImage: "chevron.left")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(backTitle == "Back" ? "Back" : "Back to \(backTitle)")
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Audio Plugin Mixer")
                    .font(.headline)
                HStack(spacing: 6) {
                    Circle()
                        .fill(audioModeDotColor)
                        .frame(width: 7, height: 7)
                    Text(audioModeLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if audioMode == .localMonitor {
                        Text("· Zero network uplink")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private func permissionBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.14))
    }

    private func activateMixerLease() {
        switch store.microphonePermissionStatus {
        case .granted:
            do {
                try store.acquireAudioLease(.audioMixer)
                audioMode = store.audioSessionCoordinator.currentMode
                permissionErrorMessage = nil
            } catch {
                permissionErrorMessage = error.localizedDescription
            }
        case .denied:
            permissionErrorMessage = "Microphone access is denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone for live IN metering."
        case .restricted:
            permissionErrorMessage = "Microphone access is restricted by system policy. You can still configure plugin chains and presets."
        case .undetermined:
            permissionErrorMessage = nil
            Task { @MainActor in
                do {
                    try await store.acquireAudioLeaseWithPermissionCheck(.audioMixer)
                    if !isMixerVisible {
                        store.releaseAudioLease(.audioMixer)
                        return
                    }
                    audioMode = store.audioSessionCoordinator.currentMode
                    permissionErrorMessage = nil
                } catch MumboAudioSessionError.microphonePermissionDenied {
                    if isMixerVisible {
                        permissionErrorMessage = "Microphone access was denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone for live IN metering."
                    }
                } catch MumboAudioSessionError.microphonePermissionRestricted {
                    if isMixerVisible {
                        permissionErrorMessage = "Microphone access is restricted by system policy. You can still configure plugin chains and presets."
                    }
                } catch {
                    if isMixerVisible {
                        permissionErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: - Track Selection (IN / MON / M1 / M2)

    private var trackSidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(MumboTrackKey.fixedTracks, id: \.rawKey) { track in
                        trackSidebarRow(track)
                    }
                    if !remoteUserTracks.isEmpty {
                        Divider()
                            .padding(.vertical, 4)
                        Text(MumboAudioMixLocalization.l10n("Remote Users"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                        ForEach(remoteUserTracks, id: \.track.rawKey) { item in
                            trackSidebarRow(item.track, displayNameOverride: item.displayName)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Text("Buffer")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(meterSnapshot.bufferFrames)f · \(meterSnapshot.sampleRateHz / 1000) kHz")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
        .padding(12)
        .background(.ultraThinMaterial)
    }

    private func trackSidebarRow(_ track: MumboTrackKey, displayNameOverride: String? = nil) -> some View {
        let isSelected = selectedTrack == track
        let count = rackManager.plugins(for: track.rawKey).count
        let titleText = displayNameOverride ?? track.displayTitle
        let remoteMixState: MumboPerUserAudioMixControlState? = {
            if case let .remoteUser(identity) = track {
                return remoteControlState(for: identity)
            }
            return nil
        }()

        return Button {
            selectedTrack = track
        } label: {
            HStack(spacing: 10) {
                Text(track.shortBadge)
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(width: 34, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.white.opacity(0.92) : Color.accentColor.opacity(0.18))
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(titleText)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if count > 0 {
                            Text("\(count)")
                                .font(.caption2.monospacedDigit())
                                .contentTransition(.numericText())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(
                                        isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.14)
                                    )
                                )
                                .transition(MumboMotionTokens.badgePopTransition(reduceMotion: reduceMotion))
                        }
                    }
                    .animation(MumboMotionTokens.badgePop(reduceMotion: reduceMotion), value: count)
                    if let remoteMixState {
                        MumboAudioMixRouteBadge(
                            kind: remoteMixState.badgeKind,
                            isPending: remoteMixState.isPending,
                            isOnAccentBackground: isSelected
                        )
                    } else {
                        Text(track.displaySubtitle)
                            .font(.caption2)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            )
            .animation(
                MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                value: isSelected
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var compactTrackStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MumboTrackKey.fixedTracks, id: \.rawKey) { track in
                    let isSelected = selectedTrack == track
                    Button {
                        selectedTrack = track
                    } label: {
                        HStack(spacing: 6) {
                            Text(track.shortBadge)
                                .font(.caption2.weight(.bold).monospaced())
                            Text(track.displayTitle)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        #if os(iOS)
                        .frame(minHeight: MumboAudioMixStyle.iosMinimumTouchTargetHeight)
                        #endif
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.1))
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .animation(
                            MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                            value: isSelected
                        )
                    }
                    .buttonStyle(.plain)
                }
                ForEach(remoteUserTracks, id: \.track.rawKey) { item in
                    let isSelected = selectedTrack == item.track
                    let state = remoteControlState(for: item.identity)
                    Button {
                        selectedTrack = item.track
                    } label: {
                        HStack(spacing: 6) {
                            Text(item.track.shortBadge)
                                .font(.caption2.weight(.bold).monospaced())
                            Text(item.displayName)
                                .font(.caption.weight(.medium))
                            Image(systemName: state.badgeKind.systemImage)
                                .font(.caption2)
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        #if os(iOS)
                        .frame(minHeight: MumboAudioMixStyle.iosMinimumTouchTargetHeight)
                        #endif
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.1))
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .animation(
                            MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion),
                            value: isSelected
                        )
                        .animation(
                            MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                            value: state.badgeKind
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.displayName)
                    .accessibilityValue(state.badgeKind.accessibilityValue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft)
    }

    // MARK: - Detail Pane

    @ViewBuilder
    private func mixerResponsiveContent(isWide: Bool) -> some View {
        if isWide {
            HStack(spacing: 0) {
                trackSidebar
                    .frame(width: 228)
                Divider()
                detailPane
            }
        } else {
            VStack(spacing: 0) {
                compactTrackStrip
                Divider()
                detailPane
            }
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            if rackManager.isSafeModeActive {
                safeModeBanner
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if case let .remoteUser(identity) = selectedTrack {
                        MumboRemoteTrackMixHeaderCard(
                            displayName: remoteTrackDisplayName(for: identity),
                            controlState: remoteControlState(for: identity),
                            onSetManualSplit: { split in
                                store.setParticipantManualSplit(id: identity, split: split)
                            },
                            onSwitchToServerMixed: {
                                store.setDownlinkAudioMode(.mixed)
                            }
                        )
                        .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                    }
                    trackSendsCard
                    meterStrip
                    pluginChainCard
                }
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: selectedTrack
                )
                .padding(16)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)

            Divider()

            presetBar
        }
        .animation(
            MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion),
            value: rackManager.isSafeModeActive
        )
    }

    private var safeModeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.orange)
            Text("Safe Mode is active — AU plugin DSP processing is bypassed while your chains stay intact.")
                .font(.caption.weight(.medium))
            Spacer()
            Button("Exit Safe Mode") {
                Task { await rackManager.exitSafeMode() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.14))
    }

    // MARK: - Track Sends Card

    private var trackSendsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Track Sends")
                    .font(.headline)
                Spacer()
                if selectedTrack.isMasterBus {
                    Text("Anti-comb-filter active")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            if selectedTrack == .input {
                Text("Choose which tracks receive Input Track, and whether each send is audible audio or sidechain-only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    sendTargetChip(destination: .sidetone, allowedModes: [.audio])
                    sendTargetChip(destination: .masterBus1, allowedModes: [.audio, .sidechain])
                    sendTargetChip(destination: .masterBus2, allowedModes: [.audio, .sidechain])
                }

                if meterSnapshot.sidetoneEnabled {
                    Label(
                        "Local sidetone monitor is active (uplink capture untouched). Use headphones to avoid feedback.",
                        systemImage: "headphones"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            } else if selectedTrack == .sidetone {
                Label(
                    "Sidetone Track only receives audio sends from Input Track and plays locally without altering uplink.",
                    systemImage: "headphones"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if case let .remoteUser(identity) = selectedTrack {
                Label(
                    isSelectedRemoteTrackInServerMix
                        ? MumboAudioMixLocalization.l10n("Track is in Server Mix — local effects apply once split out.")
                        : "\(remoteTrackDisplayName(for: identity)) is split onto a dedicated local track so per-user plugins run before final playback.",
                    systemImage: isSelectedRemoteTrackInServerMix
                        ? MumboAudioMixStyle.serverMixSymbol
                        : MumboAudioMixStyle.splitTrackSymbol
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .id(isSelectedRemoteTrackInServerMix)
                .transition(.opacity)
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: isSelectedRemoteTrackInServerMix
                )
            } else {
                Label(
                    "\(selectedTrack.displayTitle) is a post-mix output bus. It cannot emit sends and never double-mixes upstream audio sends.",
                    systemImage: "shield.checkered"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                masterBusSidechainSection(for: selectedTrack)
            }

            if let sendError = rackManager.lastSendError {
                Text(sendError)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private func masterBusSidechainSection(for track: MumboTrackKey) -> some View {
        let statuses = rackManager.incomingSidechainStatuses(for: track.rawKey)
        let currentDuckGain = track == .masterBus1
            ? meterSnapshot.masterBus1DuckGain
            : meterSnapshot.masterBus2DuckGain
        let isDuckingActive = track == .masterBus1
            ? meterSnapshot.masterBus1SidechainActive
            : meterSnapshot.masterBus2SidechainActive
        let hasLiveInputSidechain = statuses.contains { $0.isAvailable && $0.route.sourceKey == MumboTrackKey.input.rawKey }
        let grDB = MumboSidechainDuckingConfig.gainToDB(currentDuckGain)

        return VStack(alignment: .leading, spacing: 8) {
            Divider()

            HStack {
                Text("Sidechain Sources")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if isDuckingActive {
                    Text(grDB < -0.2 ? String(format: "GR %.1f dB", grDB) : "Ready")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(grDB < -0.2 ? .orange : .green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((grDB < -0.2 ? Color.orange : Color.green).opacity(0.16)))
                }
            }

            if statuses.isEmpty {
                Label(
                    "No sidechain source connected. Enable Input → \(track.displayTitle) (Sidechain Only) on Input Track to duck this bus.",
                    systemImage: "arrow.triangle.branch"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            } else {
                ForEach(statuses) { status in
                    if status.isAvailable {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.branch")
                                .foregroundStyle(Color.accentColor)
                            Text("\(status.displayName) (Pre-Fader)")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Button("Remove", role: .destructive) {
                                rackManager.removeSendRoute(id: status.route.id)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
                    } else {
                        // Unavailable sidechain source placeholder (preserves persisted route config).
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(status.displayName) — Unavailable")
                                    .font(.caption.weight(.medium))
                                if let reason = status.placeholderReason {
                                    Text(reason)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Remove", role: .destructive) {
                                rackManager.removeSendRoute(id: status.route.id)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.orange.opacity(0.12))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                        )
                    }
                }
            }

            if hasLiveInputSidechain {
                duckingControlsCard
            }
        }
    }

    private var duckingControlsCard: some View {
        let config = rackManager.sidechainDuckingConfig
        return VStack(alignment: .leading, spacing: 6) {
            Toggle("Ducking Enabled", isOn: Binding(
                get: { config.enabled },
                set: { enabled in
                    var next = config
                    next.enabled = enabled
                    rackManager.updateSidechainDuckingConfig(next)
                }
            ))
            .font(.caption.weight(.medium))

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "Threshold %.2f", config.thresholdLinear))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(config.thresholdLinear) },
                            set: { val in
                                var next = config
                                next.thresholdLinear = Float(val)
                                rackManager.updateSidechainDuckingConfig(next)
                            }
                        ),
                        in: 0.01...0.50
                    )
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "Ratio %.1f:1", config.ratio))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(config.ratio) },
                            set: { val in
                                var next = config
                                next.ratio = Float(val)
                                rackManager.updateSidechainDuckingConfig(next)
                            }
                        ),
                        in: 1.0...16.0
                    )
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "Release %.0f ms", config.releaseSeconds * 1000))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(config.releaseSeconds) },
                            set: { val in
                                var next = config
                                next.releaseSeconds = Float(val)
                                rackManager.updateSidechainDuckingConfig(next)
                            }
                        ),
                        in: 0.02...0.80
                    )
                }
            }
            .disabled(!config.enabled)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    private func sendTargetChip(destination: MumboTrackKey, allowedModes: [TrackSendMode]) -> some View {
        let activeRoute = rackManager.outgoingSends(from: MumboTrackKey.input.rawKey)
            .first { $0.destinationKey == destination.rawKey }
        let isEnabled = activeRoute != nil
        let duckGain: Float? = {
            guard activeRoute?.mode == .sidechain else { return nil }
            if destination == .masterBus1 { return meterSnapshot.masterBus1DuckGain }
            if destination == .masterBus2 { return meterSnapshot.masterBus2DuckGain }
            return nil
        }()

        return Menu {
            Button {
                rackManager.removeSendRoute(
                    sourceKey: MumboTrackKey.input.rawKey,
                    destinationKey: destination.rawKey
                )
            } label: {
                Label("Off", systemImage: isEnabled ? "circle" : "checkmark")
            }

            ForEach(allowedModes, id: \.rawValue) { mode in
                Button {
                    rackManager.addSendRoute(
                        sourceKey: MumboTrackKey.input.rawKey,
                        destinationKey: destination.rawKey,
                        mode: mode
                    )
                } label: {
                    let selected = activeRoute?.mode == mode
                    Label(
                        mode == .audio ? "Audio Send" : "Sidechain Only",
                        systemImage: selected ? "checkmark" : (mode == .audio ? "waveform" : "arrow.triangle.branch")
                    )
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isEnabled ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(destination.displayTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let activeRoute {
                        let modeLabel = activeRoute.mode == .audio ? "Audio" : "Sidechain"
                        if let duckGain, duckGain < 0.98 {
                            Text("\(modeLabel) · \(String(format: "%.0f dB", MumboSidechainDuckingConfig.gainToDB(duckGain)))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.orange)
                        } else {
                            Text(modeLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isEnabled ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isEnabled ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Live Meter Strip

    private var meterStrip: some View {
        HStack(spacing: 12) {
            trackMeter(
                label: "IN",
                level: MumboAudioDSPHelpers.displayMeterLevel(rms: meterSnapshot.inputRMS, peak: meterSnapshot.inputPeak),
                activeCount: meterSnapshot.activeInputPlugins
            )
            trackMeter(
                label: "MON",
                level: MumboAudioDSPHelpers.displayMeterLevel(rms: meterSnapshot.sidetoneRMS, peak: meterSnapshot.sidetonePeak),
                activeCount: meterSnapshot.activeSidetonePlugins
            )
            trackMeter(
                label: "M1",
                level: MumboAudioDSPHelpers.displayMeterLevel(rms: meterSnapshot.outputRMS, peak: meterSnapshot.outputPeak),
                activeCount: meterSnapshot.activeMasterPlugins
            )
            trackMeter(
                label: "M2",
                level: MumboAudioDSPHelpers.displayMeterLevel(rms: meterSnapshot.masterBus2RMS, peak: meterSnapshot.masterBus2Peak),
                activeCount: meterSnapshot.activeMasterBus2Plugins
            )
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private func trackMeter(label: String, level: Float, activeCount: Int) -> some View {
        let dbfsLabel = MumboAudioDSPHelpers.formattedDBFS(fromNormalized: level, showInfinityAtFloor: true)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption2.weight(.bold).monospaced())
                Spacer()
                Text("\(activeCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            AudioBarView(
                level: level,
                lower: MumboVADConfiguration.defaultLowerThreshold,
                upper: MumboVADConfiguration.defaultUpperThreshold,
                height: 10
            )
            .accessibilityLabel("\(label) level")
            .accessibilityValue(dbfsLabel)
            Text(dbfsLabel)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Plugin Chain Card

    private var pluginChainCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Plugin Chain")
                        .font(.headline)
                    Text("\(slots.count) / \(slotCount) insert slots used (max \(MumboAudioRackConfig.maxInsertSlots))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Menu {
                    ForEach([4, 8, 12, 16, 24, 32, 64, 100], id: \.self) { count in
                        Button("\(count) Slots") {
                            rackManager.setSlotCount(count, for: trackKey)
                        }
                    }
                } label: {
                    Label("\(slotCount) Slots", systemImage: "square.grid.2x2")
                }
                .menuStyle(.borderlessButton)

                Button {
                    showingPicker = true
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(slots.count >= MumboAudioRackConfig.maxInsertSlots)
            }

            if isSelectedRemoteTrackInServerMix {
                HStack(spacing: 8) {
                    Image(systemName: MumboAudioMixStyle.serverMixSymbol)
                        .foregroundStyle(.secondary)
                    Text(MumboAudioMixLocalization.l10n("Track is in Server Mix — local effects apply once split out."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            if slots.isEmpty {
                VStack(spacing: 6) {
                    Text("No Effects")
                        .font(.subheadline.weight(.medium))
                    Text("Choose a plugin for each insert, enable it when needed, open its editor, and set its mix.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }

            ForEach(Array(slots.enumerated()), id: \.element.id) { index, plugin in
                pluginSlotRow(index: index, plugin: plugin)
            }

            let emptySlotCount = max(0, min(slotCount - slots.count, 8))
            if emptySlotCount > 0 {
                ForEach(0..<emptySlotCount, id: \.self) { offset in
                    emptySlotRow(slotNumber: slots.count + offset + 1)
                }
            }
        }
        .padding(14)
        .animation(
            MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
            value: isSelectedRemoteTrackInServerMix
        )
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private func pluginSlotRow(index: Int, plugin: MumboTrackPlugin) -> some View {
        let isAutoBypassed = rackManager.autoBypassedPluginIDs.contains(plugin.id)
        let loadError = rackManager.lastLoadErrorByPlugin[plugin.id]
        let categoryLabel = rackManager.category(for: plugin)
        let isCustomCat = rackManager.isCustomCategory(for: plugin.identifier)

        return HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)

            Button {
                rackManager.toggleBypass(pluginID: plugin.id, on: trackKey)
            } label: {
                let isEffectivelyProcessing = !plugin.bypassed && !isSelectedRemoteTrackInServerMix
                Image(systemName: plugin.bypassed ? "power.circle" : "power.circle.fill")
                    .font(.title3)
                    .foregroundStyle(isEffectivelyProcessing ? Color.green : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .animation(
                        MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                        value: isEffectivelyProcessing
                    )
            }
            .buttonStyle(MumboInteractivePressButtonStyle())
            .help(plugin.bypassed ? "Enable plugin" : "Bypass plugin")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle((plugin.bypassed || isSelectedRemoteTrackInServerMix) ? .secondary : .primary)
                    if isAutoBypassed {
                        Text("AUTO-BYPASSED")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.orange)
                            .transition(.opacity)
                    } else if isSelectedRemoteTrackInServerMix && !plugin.bypassed {
                        Text(MumboAudioMixLocalization.l10n("Server Mix"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    }
                }
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: isAutoBypassed
                )
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: isSelectedRemoteTrackInServerMix
                )
                .animation(
                    MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                    value: plugin.bypassed
                )
                HStack(spacing: 6) {
                    Text(plugin.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(categoryLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isCustomCat ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(isCustomCat ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08))
                        )
                }
                if let loadError {
                    Text(loadError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 1) {
                Text("Mix \(Int((plugin.mix * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if abs(plugin.stageGain - 1.0) > 0.01 {
                    Text("Gain \(Int((plugin.stageGain * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(plugin.stageGain > 1.0 ? .orange : .secondary)
                }
            }

            Button {
                rackManager.movePlugin(id: plugin.id, on: trackKey, direction: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)

            Button {
                rackManager.movePlugin(id: plugin.id, on: trackKey, direction: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(index >= slots.count - 1)

            Button {
                editingPlugin = plugin
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(role: .destructive) {
                rackManager.removePlugin(id: plugin.id, from: trackKey)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(plugin.bypassed ? 0.06 : 0.14))
        )
        .contextMenu {
            Menu("Category") {
                ForEach(rackManager.availableCategories, id: \.self) { category in
                    Button {
                        rackManager.setCategoryOverride(category, for: plugin.identifier)
                    } label: {
                        Label(category, systemImage: categoryLabel == category ? "checkmark" : "tag")
                    }
                }
                Divider()
                Button {
                    customCategoryName = categoryLabel
                    categoryOverridePlugin = plugin
                } label: {
                    Label("Custom Category…", systemImage: "plus")
                }
                if isCustomCat {
                    Button(role: .destructive) {
                        rackManager.setCategoryOverride(nil, for: plugin.identifier)
                    } label: {
                        Label("Reset to Auto", systemImage: "arrow.counterclockwise")
                    }
                }
            }
        }
    }

    private func emptySlotRow(slotNumber: Int) -> some View {
        Button {
            showingPicker = true
        } label: {
            HStack(spacing: 10) {
                Text("\(slotNumber)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 22, alignment: .trailing)

                Label("Select Plugin", systemImage: "chevron.up.chevron.down")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(slots.count >= MumboAudioRackConfig.maxInsertSlots)
    }

    // MARK: - Preset Bar & One-Click Undo

    private var presetBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    if rackManager.presets.isEmpty {
                        Text("No saved presets")
                    } else {
                        ForEach(rackManager.presets) { preset in
                            Button(preset.name) {
                                Task {
                                    await rackManager.applyPreset(preset, to: trackKey)
                                    statusMessage = "Applied \"\(preset.name)\"."
                                }
                            }
                        }
                    }
                } label: {
                    Label("Apply Preset", systemImage: "folder")
                }

                Button {
                    Task {
                        if await rackManager.restorePreviousChain(for: trackKey) {
                            statusMessage = "Restored previous chain."
                        }
                    }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(!canRestorePrevious)
                .help("Restore the chain snapshot captured before the last preset was applied.")
                .accessibilityLabel("Restore Previous Chain")

                Button {
                    newPresetName = "\(selectedTrack.displayTitle) Chain"
                    showingSavePresetAlert = true
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .disabled(slots.isEmpty)

                Button {
                    exportCurrentChain()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(slots.isEmpty)

                Button {
                    showingImporter = true
                } label: {
                    Label("Import", systemImage: "doc.badge.plus")
                }

                Spacer()

                Text("\(meterSnapshot.sampleRateHz / 1000) kHz · \(meterSnapshot.bufferFrames)f")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func exportCurrentChain() {
        let preset = MumboAudioPluginChainPreset(name: selectedTrack.displayTitle, slotCount: slotCount, plugins: slots)
        do {
            let data = try rackManager.exportPresetJSON(preset, from: trackKey)
            exportDocument = MumboPresetDocument(data: data)
            showingExporter = true
        } catch {
            statusMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case let .success(url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let imported = try rackManager.importPresetJSON(data)
                statusMessage = "Imported \"\(imported.name)\"."
            } catch {
                statusMessage = "Import failed: \(error.localizedDescription)"
            }
        case let .failure(error):
            statusMessage = "Import cancelled: \(error.localizedDescription)"
        }
    }
}

#if os(macOS)
private struct MixerMacToolbarBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbarBackgroundVisibility(.automatic, for: .windowToolbar)
        } else {
            content
        }
    }
}

private final class MumboWeakWindowBox {
    weak var window: NSWindow?
}

private struct MumboMixerWindowObserver: NSViewRepresentable {
    let windowBox: MumboWeakWindowBox

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.windowBox = windowBox
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.windowBox = windowBox
        if let window = nsView.window, windowBox.window !== window {
            windowBox.window = window
        }
    }

    final class ObserverView: NSView {
        weak var windowBox: MumboWeakWindowBox?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, windowBox?.window !== window {
                windowBox?.window = window
            }
        }
    }
}
#endif
