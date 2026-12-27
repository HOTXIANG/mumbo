import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Segmented tabs inside `GoLiveSheetView`.
public enum GoLiveTab: String, CaseIterable, Identifiable, Equatable, Sendable {
    case quickShare
    case whipStream

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quickShare: return "Quick Share"
        case .whipStream: return "WHIP Stream"
        }
    }
}

/// Unified Apple-HIG broadcast sheet offering:
/// - Track 1: Direct Screen / Window Share (ScreenCaptureKit echo-free audio, SFrame E2EE compatible)
/// - Track 2: Self-Service Channel WHIP Low-Latency Ingest (OBS 30+ / FFmpeg, fail-closed on E2EE)
public struct GoLiveSheetView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    public let channel: MumboChannel
    public let initialTab: GoLiveTab
    public let onDismiss: () -> Void

    @State private var selectedTab: GoLiveTab
    @State private var selectedSharePreset: ScreenShareQualityPreset
    @State private var includeSystemAudio: Bool = false
    @State private var showCursor: Bool = true
    @State private var whipTitle: String = ""
    @State private var whipPreset: LiveWhipPreset = .bypass
    @State private var channelPassword: String = ""
    @State private var revealStreamKey: Bool = false
    @State private var showingUncopiedCloseWarning: Bool = false
    @State private var didCopyURL: Bool = false
    @State private var didCopyKey: Bool = false

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore,
        channel: MumboChannel,
        initialTab: GoLiveTab = .quickShare,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.channel = channel
        self.initialTab = initialTab
        self.onDismiss = onDismiss
        self._selectedTab = State(initialValue: initialTab)
        self._selectedSharePreset = State(initialValue: preferences.defaultScreenSharePreset)
    }

    private var liveMeta: ChannelLiveMeta? {
        store.channelLiveMetaByChannel[channel.id]
    }

    private var isE2EEChannel: Bool {
        channel.isE2EEEnabled || (liveMeta?.e2eeEnabled ?? false)
    }

    private var isWhipAvailable: Bool {
        liveMeta?.whipAvailable ?? true
    }

    private var hasWhipCapacity: Bool {
        if let meta = liveMeta {
            return meta.hasCapacity || store.activeWhipSession != nil
        }
        return true
    }

    private var whipDisabledReason: String? {
        if isE2EEChannel {
            return "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead."
        }
        if !isWhipAvailable {
            return "WHIP streaming is not configured or unavailable on this server."
        }
        if !hasWhipCapacity {
            let maxCount = liveMeta?.maxConcurrentStreams ?? 2
            return "This channel already has the maximum of \(maxCount) concurrent live streams."
        }
        return nil
    }

    private var remainingTitleChars: Int {
        max(0, CreateWhipIngressRequest.maxTitleLength - whipTitle.count)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Broadcast Mode", selection: $selectedTab) {
                        ForEach(GoLiveTab.allCases) { tab in
                            Text(tab.displayName).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Broadcast mode")

                    if selectedTab == .quickShare {
                        quickShareSection
                    } else {
                        whipStreamSection
                    }
                }
                .padding(20)
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
            Divider()
            footerBar
        }
        #if os(macOS)
        .frame(width: 480, height: 540)
        #endif
        .alert("Close without copying stream key?", isPresented: $showingUncopiedCloseWarning) {
            Button("Keep Open", role: .cancel) {}
            Button("Close & Wipe Key", role: .destructive) {
                finalizeDismiss()
            }
        } message: {
            Text("The one-time WHIP stream key will be wiped from memory immediately when this sheet closes. The remote stream will remain active until stopped.")
        }
        .onDisappear {
            store.wipeActiveWhipSecret()
            channelPassword = ""
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3.weight(.semibold))
                .foregroundStyle(LiveStageVisualTokens.liveRedColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Go Live")
                    .font(.headline)
                Text("Broadcasting to #\(channel.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let splitLabel = liveMeta?.splitBadgeLabel ?? (store.activeChannelID == channel.id ? store.splitStreamState.badgeLabel : nil) {
                SplitNodeRoutingBadge(
                    label: splitLabel,
                    isError: store.activeChannelID == channel.id && store.splitStreamError != nil
                )
            }
            if let meta = liveMeta {
                Text("\(meta.activeCount)/\(meta.maxConcurrentStreams) active")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.regularMaterial)
    }

    // MARK: - Track 1: Quick Share

    private var quickShareSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.green)
                Text("End-to-End Encryption (SFrame) Compatible")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                Spacer()
            }
            .padding(10)
            .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 6) {
                Text("Quality Preset")
                    .font(.subheadline.weight(.semibold))
                Picker("Quality Preset", selection: $selectedSharePreset) {
                    ForEach(ScreenShareQualityPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Screen share quality preset")

                Text(presetDescription(selectedSharePreset))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Share System Audio", isOn: $includeSystemAudio)
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "ear.trianglebadge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Excludes Mumbo voice audio to prevent echo.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 2)

                Toggle("Show Cursor", isOn: $showCursor)
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if !store.channelMediaACL.allowScreenShare && !store.isScreenShareEnabled {
                Label("Screen sharing is disabled by this channel's permissions.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                if store.isScreenShareEnabled {
                    Button(role: .destructive) {
                        Task { await store.stopDirectScreenShare() }
                    } label: {
                        Label("Stop Sharing", systemImage: "stop.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveStageVisualTokens.liveRedColor)
                } else {
                    Button {
                        let config = ScreenShareCaptureOptionsConfig(
                            preset: selectedSharePreset,
                            showCursor: showCursor,
                            includeSystemAudio: includeSystemAudio,
                            excludeCurrentProcessAudio: true
                        )
                        Task {
                            let ok = await store.startDirectScreenShare(config: config)
                            if ok { finalizeDismiss() }
                        }
                    } label: {
                        Label("Start Sharing", systemImage: "rectangle.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.channelMediaACL.allowScreenShare)
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Track 2: WHIP Stream

    private var whipStreamSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let reason = whipDisabledReason {
                whipDisabledBanner(reason: reason)
            } else if let session = store.activeWhipSession {
                activeWhipSessionCard(session: session)
            } else {
                whipCreateForm
            }

            if let error = store.whipError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            obsQuickSetupHint
        }
    }

    private func whipDisabledBanner(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text(isE2EEChannel ? "Disabled in E2EE Channel" : "WHIP Unavailable")
                    .font(.subheadline.weight(.semibold))
            }
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            if isE2EEChannel {
                Button("Switch to Quick Share") {
                    selectedTab = .quickShare
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }

    private var whipCreateForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Stream Title")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(remainingTitleChars) left")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                TextField("e.g. Friday Jam Session", text: $whipTitle)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: whipTitle) { _, newValue in
                        if newValue.count > CreateWhipIngressRequest.maxTitleLength {
                            whipTitle = String(newValue.prefix(CreateWhipIngressRequest.maxTitleLength))
                        }
                    }
                    .accessibilityLabel("WHIP stream title")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Ingest Preset")
                    .font(.subheadline.weight(.semibold))
                Picker("Ingest Preset", selection: $whipPreset) {
                    ForEach(LiveWhipPreset.allCases) { preset in
                        Text(preset.shortLabel).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("WHIP ingest preset")
                Text(whipPreset.detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if store.whipPasswordRequiredChannelID == channel.id || channel.hasPassword == true {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Channel Password")
                        .font(.subheadline.weight(.semibold))
                    SecureField("Required to authorize WHIP ingress", text: $channelPassword)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Channel password")
                }
            }

            Button {
                let pwd = channelPassword.isEmpty ? nil : channelPassword
                Task {
                    let ok = await store.startWhipIngress(title: whipTitle, preset: whipPreset, password: pwd)
                    if ok {
                        channelPassword = ""
                        didCopyURL = false
                        didCopyKey = false
                    }
                }
            } label: {
                HStack {
                    if store.isWhipOperationInFlight {
                        ProgressView().controlSize(.small)
                    }
                    Label("Create Stream Key", systemImage: "key.fill")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isWhipOperationInFlight)
        }
    }

    private func activeWhipSessionCard(session: ActiveWhipSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("WHIP Endpoint Ready", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Spacer()
                Text(session.preset.shortLabel)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("WHIP Server URL")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(session.whipURL)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Button(didCopyURL ? "Copied" : "Copy") {
                        copyToPasteboard(session.whipURL)
                        didCopyURL = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("One-Time Stream Key")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Cleared on close")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    Group {
                        if session.isSecretWiped {
                            Text("Wiped from memory")
                                .font(.caption.italic())
                                .foregroundStyle(.secondary)
                        } else if revealStreamKey {
                            Text(session.streamKey)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text(String(repeating: "•", count: 24))
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Button {
                        revealStreamKey.toggle()
                    } label: {
                        Image(systemName: revealStreamKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(session.isSecretWiped)
                    .accessibilityLabel(revealStreamKey ? "Hide stream key" : "Reveal stream key")

                    Button(didCopyKey ? "Copied" : "Copy") {
                        guard session.hasLiveSecret else { return }
                        copyToPasteboard(session.streamKey)
                        store.markWhipStreamKeyCopied()
                        didCopyKey = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!session.hasLiveSecret)
                    .accessibilityLabel("Copy stream key")
                }
            }

            if let expires = session.idleExpiresAt, !expires.isEmpty {
                Label("Auto-expires if idle after \(expires).", systemImage: "clock")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    let pwd = channelPassword.isEmpty ? nil : channelPassword
                    Task {
                        didCopyKey = false
                        didCopyURL = false
                        revealStreamKey = false
                        await store.resetWhipIngress(title: session.title, preset: session.preset, password: pwd)
                    }
                } label: {
                    Label("Reset Key", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(store.isWhipOperationInFlight)

                Spacer()

                Button(role: .destructive) {
                    Task { await store.stopWhipIngress() }
                } label: {
                    Label("Stop Stream", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveStageVisualTokens.liveRedColor)
                .disabled(store.isWhipOperationInFlight)
            }
            .padding(.top, 4)
        }
        .padding(14)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var obsQuickSetupHint: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("OBS 30+ / FFmpeg Quick Setup")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("In OBS → Settings → Stream, choose Service: WHIP, paste the WHIP Server URL and Bearer Token (Stream Key). Enable H.264 baseline/main with B-frames off for lowest glass-to-glass latency.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var footerBar: some View {
        HStack {
            Text("Stream keys are never saved to disk or logs.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Done") {
                if let session = store.activeWhipSession, session.hasLiveSecret && !session.hasCopiedStreamKey {
                    showingUncopiedCloseWarning = true
                } else {
                    finalizeDismiss()
                }
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }

    private func finalizeDismiss() {
        store.dismissGoLiveSheet()
        channelPassword = ""
        revealStreamKey = false
        onDismiss()
    }

    private func presetDescription(_ preset: ScreenShareQualityPreset) -> String {
        switch preset {
        case .p720_30: return "Balanced bandwidth (1280×720 @ 30 fps, up to 2.5 Mbps)."
        case .p1080_60: return "Crisp motion (1920×1080 @ 60 fps, up to 6 Mbps)."
        case .source: return "Native display/window resolution (up to 10 Mbps)."
        }
    }

    private func copyToPasteboard(_ value: String) {
        #if os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = value
        #endif
    }
}
