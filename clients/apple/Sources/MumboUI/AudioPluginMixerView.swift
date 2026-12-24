import MumboCore
import SwiftUI
import UniformTypeIdentifiers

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

/// Decomposed DAW Audio Plugin Mixer view supporting Input Track & Master Bus chains,
/// live VU metering, Safe Mode recovery banner, and JSON preset import/export.
public struct AudioPluginMixerView: View {
    @ObservedObject var rackManager: AudioPluginRackManager
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTrack: MumboTrackKey = .input
    @State private var meterSnapshot: MumboAudioRackMeterSnapshot = .empty
    @State private var showingPicker = false
    @State private var editingPlugin: MumboTrackPlugin?
    @State private var showingSavePresetAlert = false
    @State private var newPresetName: String = ""
    @State private var exportDocument: MumboPresetDocument?
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var statusMessage: String?

    public init(rackManager: AudioPluginRackManager, store: MumboSessionStore) {
        self.rackManager = rackManager
        self.store = store
    }

    private var trackKey: String { selectedTrack.rawKey }
    private var slots: [MumboTrackPlugin] { rackManager.plugins(for: trackKey) }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if rackManager.isSafeModeActive {
                    safeModeBanner
                }

                Picker("Track", selection: $selectedTrack) {
                    Text("Input Track (Mic)").tag(MumboTrackKey.input)
                    Text("Master Bus (Output)").tag(MumboTrackKey.masterBus)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                meterStrip
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)

                Divider()

                slotList

                Divider()

                presetBar
            }
            .background(Color.secondarySystemBackground)
            .navigationTitle("Audio Plugin Mixer")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingPicker = true
                    } label: {
                        Label("Add Plugin", systemImage: "plus")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 500)
        #endif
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
        .task {
            if rackManager.discoveredPlugins.isEmpty {
                rackManager.discoverPlugins()
            }
            while !Task.isCancelled {
                meterSnapshot = store.voiceTransport.rackMeterSnapshot
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        .onAppear {
            try? store.acquireAudioLease(.audioMixer)
        }
        .onDisappear {
            store.releaseAudioLease(.audioMixer)
        }
    }

    private var safeModeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.orange)
            Text("Safe Mode is active — AU plugin DSP processing is bypassed.")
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

    private var meterStrip: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Input")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("\(meterSnapshot.activeInputPlugins) active")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                AudioBarView(level: max(meterSnapshot.inputRMS, meterSnapshot.inputPeak), lower: 0.08, upper: 0.25, height: 14)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Master Bus")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("\(meterSnapshot.activeMasterPlugins) active")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                AudioBarView(level: max(meterSnapshot.outputRMS, meterSnapshot.outputPeak), lower: 0.08, upper: 0.25, height: 14)
            }
        }
        .padding(12)
        .modifier(GlassEffectModifier(cornerRadius: 12))
    }

    private var slotList: some View {
        List {
            if slots.isEmpty {
                ContentUnavailableView(
                    "Empty Chain",
                    systemImage: "slider.horizontal.3",
                    description: Text("Add an AU/AUv3 effect to process \(selectedTrack.displayTitle) in real time.")
                )
            } else {
                ForEach(slots) { plugin in
                    pluginRow(plugin)
                }
                .onMove { source, destination in
                    rackManager.movePlugin(in: trackKey, from: source, to: destination)
                }
            }
        }
    }

    private func pluginRow(_ plugin: MumboTrackPlugin) -> some View {
        let isAutoBypassed = rackManager.autoBypassedPluginIDs.contains(plugin.id)
        let loadError = rackManager.lastLoadErrorByPlugin[plugin.id]

        return HStack(spacing: 10) {
            Button {
                rackManager.toggleBypass(pluginID: plugin.id, on: trackKey)
            } label: {
                Image(systemName: plugin.bypassed ? "power.circle" : "power.circle.fill")
                    .font(.title3)
                    .foregroundStyle(plugin.bypassed ? Color.secondary : Color.green)
            }
            .buttonStyle(.plain)
            .help(plugin.bypassed ? "Enable plugin" : "Bypass plugin")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(plugin.bypassed ? .secondary : .primary)
                    if isAutoBypassed {
                        Text("AUTO-BYPASSED")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.orange)
                    }
                }
                Text(plugin.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let loadError {
                    Text(loadError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            if abs(plugin.stageGain - 1.0) > 0.01 {
                Text("\(Int((plugin.stageGain * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(plugin.stageGain > 1.0 ? .orange : .secondary)
            }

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
        .padding(.vertical, 2)
    }

    private var presetBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    if rackManager.presets.isEmpty {
                        Text("No saved presets")
                    } else {
                        ForEach(rackManager.presets) { preset in
                            Button(preset.name) {
                                Task { await rackManager.applyPreset(preset, to: trackKey) }
                            }
                        }
                    }
                } label: {
                    Label("Apply Preset", systemImage: "folder")
                }

                Button {
                    newPresetName = "\(selectedTrack == .input ? "Mic" : "Master") Chain"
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
        let preset = MumboAudioPluginChainPreset(name: selectedTrack.displayTitle, slotCount: slots.count, plugins: slots)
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
