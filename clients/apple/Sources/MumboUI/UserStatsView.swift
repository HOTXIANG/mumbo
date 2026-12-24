import MumboCore
import SwiftUI

/// Live WebRTC, LiveKit, and AU DSP Rack statistics panel.
public struct UserStatsView: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var stats: MumboConnectionStats?
    @State private var isLoading = true

    public init(store: MumboSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let stats {
                    Section("Connection") {
                        LabeledContent("Quality") {
                            Text(stats.connectionQuality.capitalized)
                                .foregroundStyle(qualityColor(stats.connectionQuality))
                        }
                        LabeledContent("Room") {
                            Text(stats.roomName)
                                .font(.caption.monospaced())
                        }
                        LabeledContent("Round-Trip Time") {
                            if let rtt = stats.rttMs {
                                Text(String(format: "%.1f ms", rtt))
                                    .monospacedDigit()
                            } else {
                                Text("—")
                            }
                        }
                        LabeledContent("Jitter") {
                            if let jitter = stats.jitterMs {
                                Text(String(format: "%.2f ms", jitter))
                                    .monospacedDigit()
                            } else {
                                Text("—")
                            }
                        }
                    }

                    Section("Media") {
                        LabeledContent("Codec") {
                            Text(stats.audioCodec)
                                .font(.caption.monospaced())
                        }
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
                        LabeledContent("Packets Lost") {
                            Text("\(stats.packetsLost)")
                                .monospacedDigit()
                                .foregroundStyle(stats.packetsLost > 0 ? .orange : .primary)
                        }
                    }

                    Section("Audio Plugin Rack") {
                        LabeledContent("Active Input Plugins") {
                            Text("\(stats.activeInputPluginCount)")
                        }
                        LabeledContent("Active Master Plugins") {
                            Text("\(stats.activeMasterPluginCount)")
                        }
                    }
                } else if isLoading {
                    ProgressView("Gathering WebRTC statistics…")
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    Text("Join a voice channel to inspect live WebRTC & LiveKit statistics.")
                        .foregroundStyle(.secondary)
                }

                if let info = store.serverInfo {
                    ServerInfoSection(info: info, latencyMs: store.serverLatencyMs)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 420)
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
                let fetched = await store.voiceTransport.fetchConnectionStats()
                stats = fetched
                isLoading = false
                try? await Task.sleep(for: .seconds(1))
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
                Text(info.livekitURL)
                    .font(.caption.monospaced())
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
