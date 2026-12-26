import MumboCore
import SwiftUI

/// Prominent non-transmitting active audio loopback banner shown at the top of the
/// detail pane whenever `loopbackMode` is `.local` or `.server`.
public struct MumboLoopbackBannerView: View {
    public let mode: MumboLoopbackMode
    public let isOutputMuted: Bool
    public let telemetry: MumboLoopbackTelemetry?
    public let onStop: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        mode: MumboLoopbackMode,
        isOutputMuted: Bool = false,
        telemetry: MumboLoopbackTelemetry? = nil,
        onStop: @escaping () -> Void = {}
    ) {
        self.mode = mode
        self.isOutputMuted = isOutputMuted
        self.telemetry = telemetry
        self.onStop = onStop
    }

    private var accentColor: Color {
        mode == .server ? .indigo : .teal
    }

    private var titleText: String {
        switch mode {
        case .off:
            return "Audio Loopback Inactive"
        case .local:
            return isOutputMuted
                ? "Local Audio Loopback (Muted — Deafened)"
                : "Local Audio Loopback Active"
        case .server:
            return isOutputMuted
                ? "Server Audio Loopback (Muted — Deafened)"
                : "Server Audio Loopback Active"
        }
    }

    private var subtitleText: String {
        switch mode {
        case .off:
            return ""
        case .local:
            return "Not transmitting to channel · Hearing post-DSP / VAD mic"
        case .server:
            return "Not transmitting to channel · Private SFU round-trip"
        }
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: mode == .server ? "antenna.radiowaves.left.and.right" : "headphones")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.white.opacity(0.20), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text(titleText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitleText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if mode == .server, let rtt = telemetry?.rttMs {
                Text("\(Int(rtt.rounded())) ms RTT")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.18), in: Capsule())
            }

            Button {
                InteractionFeedback.cancel()
                onStop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.white.opacity(colorScheme == .light ? 0.96 : 0.92), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop audio loopback")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: mode == .server
                    ? [Color.indigo.opacity(0.95), Color.purple.opacity(0.88)]
                    : [Color.teal.opacity(0.95), Color.blue.opacity(0.86)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(.white.opacity(0.16))
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(titleText). \(subtitleText)")
    }
}

/// Reusable Apple HIG / Liquid Glass audio loopback monitoring panel shared by
/// `AudioSettingsView`, `PreferencesView`, and `docs/ui-reference/` captures.
public struct AudioLoopbackSectionView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore

    @Environment(\.colorScheme) private var colorScheme

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore? = nil
    ) {
        self.store = store
        self.preferences = preferences ?? store.preferences
    }

    private var serverDisabledReason: String? {
        store.serverLoopbackDisabledReason
    }

    private var modeStatusDescription: String {
        if store.isLoopbackStarting {
            return "Starting \(store.loopbackMode.displayName) loopback…"
        }
        switch store.loopbackMode {
        case .off:
            return "Off — select Local or Server to test your microphone without speaking in a public channel."
        case .local:
            return store.isLoopbackOutputMuted
                ? "Muted while deafened — local loopback playback is silenced."
                : "Live local monitor (post-DSP / post-VAD gate) · Channel uplink paused"
        case .server:
            if store.isLoopbackOutputMuted {
                return "Muted while deafened — server loopback playback is silenced."
            }
            if let profile = store.loopbackAudioProfile {
                return "Live SFU round-trip (\(profile.rawValue)) · Channel uplink paused"
            }
            return "Live SFU round-trip · Channel uplink paused"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            modePicker

            if let reason = serverDisabledReason {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: store.isConnectedToServer ? "exclamationmark.circle.fill" : "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Server unavailable: \(reason)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }

            if store.loopbackMode.isActive {
                HStack(spacing: 6) {
                    Circle()
                        .fill(store.loopbackMode == .server ? Color.indigo : Color.teal)
                        .frame(width: 7, height: 7)
                    Text("Not transmitting — normal channel uplink paused")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(store.loopbackMode == .server ? Color.indigo : Color.teal)
                    Spacer()
                    Button("Stop") {
                        InteractionFeedback.cancel()
                        Task { await store.stopLoopback() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    (store.loopbackMode == .server ? Color.indigo : Color.teal)
                        .opacity(colorScheme == .light ? 0.10 : 0.18),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            LoopbackLiveMeterRow(
                audioTelemetry: store.audioTelemetry,
                isLoopbackActive: store.loopbackMode.isActive,
                isOutputMuted: store.isLoopbackOutputMuted,
                lower: preferences.vadLowerThreshold,
                upper: preferences.vadUpperThreshold,
                statusDescription: modeStatusDescription
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: store.isLoopbackOutputMuted ? "speaker.slash.fill" : "speaker.wave.1.fill")
                        .font(.caption)
                        .foregroundStyle(store.isLoopbackOutputMuted ? .red : .secondary)
                        .frame(width: 16)
                    Text("Loopback Volume")
                        .font(.caption)
                    Slider(
                        value: Binding(
                            get: { store.loopbackGain },
                            set: { store.setLoopbackGain($0) }
                        ),
                        in: MumboLoopbackDefaults.gainRange
                    )
                    .accessibilityLabel("Loopback Volume")
                    .accessibilityValue("\(Int((store.loopbackGain * 100).rounded())) percent")
                    Text("\(Int((store.loopbackGain * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            headphoneFeedbackWarning

            if store.loopbackMode == .server {
                LoopbackLiveTelemetrySection(audioTelemetry: store.audioTelemetry)
            }

            if let errorMessage = store.loopbackError, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var modePicker: some View {
        HStack(spacing: 3) {
            ForEach(MumboLoopbackMode.allCases) { mode in
                let isSelected = (store.loopbackMode == mode)
                let isDisabled = (mode == .server && !store.isServerLoopbackAvailable)
                Button {
                    guard !isDisabled else { return }
                    InteractionFeedback.action()
                    Task { await store.setLoopbackMode(mode) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: symbolName(for: mode))
                            .font(.caption2.weight(.semibold))
                        Text(mode.displayName)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(segmentForeground(isSelected: isSelected, isDisabled: isDisabled, mode: mode))
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(segmentFill(for: mode))
                                .shadow(
                                    color: colorScheme == .light ? .black.opacity(0.10) : .clear,
                                    radius: 3,
                                    x: 0,
                                    y: 1
                                )
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .help(isDisabled ? (serverDisabledReason ?? "Server loopback unavailable") : mode.displayName)
                .accessibilityLabel("Loopback mode \(mode.displayName)")
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .animation(.spring(response: 0.24, dampingFraction: 0.85), value: store.loopbackMode)
    }

    private var headphoneFeedbackWarning: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "headphones")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Use Headphones to Avoid Feedback")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Loopback plays your microphone back immediately. Using open speakers can cause loud acoustic howling.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            Color.orange.opacity(colorScheme == .light ? 0.12 : 0.16),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private func symbolName(for mode: MumboLoopbackMode) -> String {
        switch mode {
        case .off: return "speaker.slash"
        case .local: return "waveform"
        case .server: return "antenna.radiowaves.left.and.right"
        }
    }

    private func segmentForeground(isSelected: Bool, isDisabled: Bool, mode: MumboLoopbackMode) -> Color {
        if isDisabled {
            return .secondary.opacity(0.45)
        }
        if isSelected {
            switch mode {
            case .off: return .primary
            case .local, .server: return .white
            }
        }
        return .primary.opacity(0.85)
    }

    private func segmentFill(for mode: MumboLoopbackMode) -> Color {
        switch mode {
        case .off:
            return colorScheme == .light ? .white : Color.systemGray2
        case .local:
            return .teal
        case .server:
            return .indigo
        }
    }
}

/// Compact 4-metric SFU round-trip telemetry card for Server loopback mode.
public struct LoopbackTelemetryGridView: View {
    public let telemetry: MumboLoopbackTelemetry?

    @Environment(\.colorScheme) private var colorScheme

    public init(telemetry: MumboLoopbackTelemetry?) {
        self.telemetry = telemetry
    }

    private var rttText: String {
        guard let rtt = telemetry?.rttMs else { return "—" }
        return String(format: "%.0f ms", rtt)
    }

    private var jitterText: String {
        guard let jitter = telemetry?.jitterMs else { return "—" }
        return String(format: "%.1f ms", jitter)
    }

    private var lossText: String {
        guard let loss = telemetry?.packetLossRatio else { return "—" }
        return String(format: "%.1f%%", loss * 100.0)
    }

    private var codecText: String {
        guard let raw = telemetry?.audioCodec, !raw.isEmpty else { return "—" }
        if raw.lowercased().hasPrefix("audio/") {
            return String(raw.dropFirst("audio/".count))
        }
        return raw
    }

    private var qualityColor: Color {
        switch telemetry?.connectionQuality ?? .unknown {
        case .excellent: return .green
        case .good: return .yellow
        case .poor, .lost: return .red
        case .unknown: return .secondary
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(qualityColor)
                    .frame(width: 7, height: 7)
                Text("SFU Round-Trip Telemetry")
                    .font(.caption.weight(.semibold))
                Spacer()
                if let profile = telemetry?.audioProfile {
                    Text(profile.rawValue)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.systemGray5, in: Capsule())
                }
            }

            HStack(spacing: 8) {
                metricTile(title: "RTT", value: rttText)
                metricTile(title: "Jitter", value: jitterText)
                metricTile(title: "Loss", value: lossText)
                metricTile(title: "Codec", value: codecText)
            }
        }
        .padding(10)
        .background(
            colorScheme == .light ? Color.black.opacity(0.035) : Color.white.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .light ? 0.08 : 0.12), lineWidth: 1)
        )
    }

    private func metricTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            Color.primary.opacity(colorScheme == .light ? 0.04 : 0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }
}

private struct LoopbackLiveMeterRow: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let isLoopbackActive: Bool
    let isOutputMuted: Bool
    let lower: Double
    let upper: Double
    let statusDescription: String

    private var effectiveLevel: Float {
        guard isLoopbackActive, !isOutputMuted else { return 0.0 }
        return audioTelemetry.loopbackAudioLevel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AudioBarView(
                level: effectiveLevel,
                lower: lower,
                upper: upper,
                height: 22
            )
            HStack(alignment: .firstTextBaseline) {
                Text(statusDescription)
                    .font(.caption)
                    .foregroundStyle(isOutputMuted && isLoopbackActive ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: effectiveLevel, showInfinityAtFloor: true)) (\(Int((Double(effectiveLevel) * 100).rounded()))%)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct LoopbackLiveTelemetrySection: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore

    var body: some View {
        LoopbackTelemetryGridView(telemetry: audioTelemetry.loopbackTelemetry)
    }
}
