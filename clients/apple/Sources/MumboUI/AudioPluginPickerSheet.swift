import SwiftUI

/// Searchable modal picker for installed sandbox-safe Audio Unit / AUv3 effects.
public struct AudioPluginPickerSheet: View {
    @ObservedObject var rackManager: AudioPluginRackManager
    public let trackKey: String
    public let onSelect: (MumboDiscoveredPlugin) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""

    public init(
        rackManager: AudioPluginRackManager,
        trackKey: String,
        onSelect: @escaping (MumboDiscoveredPlugin) -> Void
    ) {
        self.rackManager = rackManager
        self.trackKey = trackKey
        self.onSelect = onSelect
    }

    private var filteredPlugins: [MumboDiscoveredPlugin] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rackManager.discoveredPlugins }
        return rackManager.discoveredPlugins.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.manufacturer.localizedCaseInsensitiveContains(query)
                || $0.typeLabel.localizedCaseInsensitiveContains(query)
        }
    }

    private var groupedPlugins: [(manufacturer: String, plugins: [MumboDiscoveredPlugin])] {
        Dictionary(grouping: filteredPlugins, by: \.manufacturer)
            .map { (manufacturer: $0.key, plugins: $0.value) }
            .sorted { $0.manufacturer.localizedCaseInsensitiveCompare($1.manufacturer) == .orderedAscending }
    }

    public var body: some View {
        NavigationStack {
            List {
                if groupedPlugins.isEmpty {
                    ContentUnavailableView(
                        "No Audio Units Found",
                        systemImage: "waveform.path.ecg",
                        description: Text("No sandbox-safe AU/AUv3 effects matched your filter.")
                    )
                } else {
                    ForEach(groupedPlugins, id: \.manufacturer) { group in
                        Section(group.manufacturer) {
                            ForEach(group.plugins) { plugin in
                                Button {
                                    InteractionFeedback.action()
                                    onSelect(plugin)
                                    dismiss()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(plugin.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text(plugin.typeLabel)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "plus.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search Audio Units")
            .navigationTitle("Add Audio Unit")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        rackManager.discoverPlugins()
                    } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
        .onAppear {
            if rackManager.discoveredPlugins.isEmpty {
                rackManager.discoverPlugins()
            }
        }
    }
}
