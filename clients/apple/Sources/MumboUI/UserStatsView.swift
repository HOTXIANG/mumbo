import MumboCore
import SwiftUI

/// Live self ↔ SFU WebRTC (`MediaQoS`), LiveKit, and AU DSP Rack statistics panel.
public struct UserStatsView: View {
    /// Refresh cadence aligned with the 2–6s WebRTC stats window.
    public static let refreshInterval: Duration = .seconds(3)

    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var qos: MediaQoSSnapshot?
    @State private var stats: MumboConnectionStats?
    @State private var isLoading = true

    public init(store: MumboSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Form {
                if qos != nil || stats != nil {
                    Section("Self ↔ SFU Link (WebRTC)") {
                        let quality = qos?.connectionQuality.rawValue ?? stats?.connectionQuality ?? "unknown"
                        LabeledContent("Quality") {
                            Text(quality.capitalized)
                                .foregroundStyle(qualityColor(quality))
                        }
                        if let roomName = stats?.roomName, !roomName.isEmpty {
                            LabeledContent("Room") {
                                Text(roomName)
                                    .font(.caption.monospaced())
                            }
                        }
                        LabeledContent("Round-Trip Time") {
                            if let rtt = qos?.rttMs ?? stats?.rttMs {
                                Text(String(format: "%.1f ms", rtt))
                                    .monospacedDigit()
                            } else {
                                Text("—")
                            }
                        }
                        LabeledContent("Jitter") {
                            if let jitter = qos?.jitterMs ?? stats?.jitterMs {
                                Text(String(format: "%.2f ms", jitter))
                                    .monospacedDigit()
                            } else {
                                Text("—")
                            }
                        }
                        if let lossRatio = qos?.packetLossRatio {
                            LabeledContent("Packet Loss") {
                                Text(String(format: "%.2f%%", lossRatio * 100.0))
                                    .monospacedDigit()
                                    .foregroundStyle(lossRatio > 0 ? .orange : .primary)
                            }
                        } else if let lost = stats?.packetsLost {
                            LabeledContent("Packets Lost") {
                                Text("\(lost)")
                                    .monospacedDigit()
                                    .foregroundStyle(lost > 0 ? .orange : .primary)
                            }
                        }
                        if let transportType = qos?.transportType {
                            LabeledContent("Transport") {
                                Text(transportType.rawValue.uppercased())
                                    .font(.caption.monospaced())
                            }
                        }
                        if let iceState = qos?.iceState {
                            LabeledContent("ICE State") {
                                Text(iceState.rawValue.capitalized)
                            }
                        }
                    }

                    Section("Media") {
                        DownlinkAudioStatsRow(status: store.downlinkAudioStatus)
                        LabeledContent("Codec") {
                            Text(qos?.audioCodec ?? stats?.audioCodec ?? "—")
                                .font(.caption.monospaced())
                        }
                        if let bitrate = qos?.bitrateKbps {
                            LabeledContent("Bitrate") {
                                Text(String(format: "%.1f kbps", bitrate))
                                    .monospacedDigit()
                            }
                        }
                        if let stats {
                            LabeledContent("Sample Rate") {
                                Text("\(stats.sampleRateHz) Hz")
                                    .monospacedDigit()
                            }
                            LabeledContent("Outbound Bitrate") {
                                Text(String(format: "%.1f kbps", stats.outboundBitrateKbps))
                                    .monospacedDigit()
                            }
                            LabeledContent("Inbound Bitrate") {
                                Text(String(format: "%.1f kbps", stats.inboundBitrateKbps))
                                    .monospacedDigit()
                            }
                        }
                    }

                    if let stats {
                        Section("Audio Plugin Rack") {
                            LabeledContent("Active Input Plugins") {
                                Text("\(stats.activeInputPluginCount)")
                            }
                            LabeledContent("Active Master Plugins") {
                                Text("\(stats.activeMasterPluginCount)")
                            }
                        }
                    }
                } else if isLoading {
                    ProgressView("Gathering WebRTC statistics…")
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    Text("Join a voice channel to inspect live self ↔ SFU WebRTC statistics.")
                        .foregroundStyle(.secondary)
                }

                Section("Scope & Privacy") {
                    Text("Client-side WebRTC stats reflect only your connection to the LiveKit SFU. Other participants' uplink packet loss and IP/region require moderator/admin permissions via the control plane.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let info = store.serverInfo {
                    LiveServerInfoSection(info: info, latencyStore: store.latencyStore)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 460)
            #endif
            .navigationTitle("Connection Stats")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                async let fetchedQoS = store.voiceTransport.fetchMediaQoS()
                async let fetchedStats = store.voiceTransport.fetchConnectionStats()
                let (nextQoS, nextStats) = await (fetchedQoS, fetchedStats)
                qos = nextQoS
                stats = nextStats
                isLoading = false
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    private func qualityColor(_ quality: String) -> Color {
        switch quality.lowercased() {
        case "excellent": return .green
        case "good": return .mint
        case "poor": return .orange
        case "lost": return .red
        default: return .secondary
        }
    }
}

public struct ServerInfoSection: View {
    public let info: MumboServerInfo
    public let latencyMs: Int?

    public init(info: MumboServerInfo, latencyMs: Int?) {
        self.info = info
        self.latencyMs = latencyMs
    }

    public var body: some View {
        Section("Server Info") {
            LabeledContent("Name") { Text(info.name) }
            LabeledContent("Version") { Text(info.version) }
            LabeledContent("Protocol") { Text(info.protocolVersion) }
            LabeledContent("LiveKit URL") {
                if let livekitURL = info.livekitURL, !livekitURL.isEmpty {
                    Text(livekitURL)
                        .font(.caption.monospaced())
                } else {
                    Text("—")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("Channels") { Text("\(info.channelCount)") }
            if let latencyMs {
                LabeledContent("Control Plane Ping") { Text("\(latencyMs) ms") }
            }
        }
    }
}

public struct ServerInfoView: View {
    public let info: MumboServerInfo
    public let latencyMs: Int?

    public init(info: MumboServerInfo, latencyMs: Int?) {
        self.info = info
        self.latencyMs = latencyMs
    }

    public var body: some View {
        Form {
            ServerInfoSection(info: info, latencyMs: latencyMs)
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("Server Info")
    }
}

private struct LiveServerInfoSection: View {
    let info: MumboServerInfo
    @ObservedObject var latencyStore: MumboLatencyStore

    var body: some View {
        ServerInfoSection(info: info, latencyMs: latencyStore.serverLatencyMs)
    }
}
