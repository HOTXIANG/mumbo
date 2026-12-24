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

/// Decomposed DAW Audio Plugin Mixer view aligned with the 4-track NeoMumble layout:
/// `IN` (Input), `MON` (Sidetone), `M1` (Master Bus 1), and `M2` (Master Bus 2),
/// with cycle-safe Track Sends, variable insert slots (default 8, max 100),
/// live VU metering, Safe Mode recovery banner, JSON preset import/export,
/// and one-click `Restore Previous Chain` undo.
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
    private var slotCount: Int { rackManager.slotCount(for: trackKey) }
    private var canRestorePrevious: Bool { rackManager.canRestorePreviousChain(for: trackKey) }

    public var body: some View {
        NavigationStack {
            Group {
                #if os(macOS)
                HStack(spacing: 0) {
                    trackSidebar
                        .frame(width: 220)
                    Divider()
                    detailPane
                }
                #else
                VStack(spacing: 0) {
                    compactTrackStrip
                    Divider()
                    detailPane
                }
                #endif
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
                    .disabled(slots.count >= MumboAudioRackConfig.maxInsertSlots)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 540)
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

    // MARK: - Track Selection (IN / MON / M1 / M2)

    private var trackSidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(MumboTrackKey.fixedTracks, id: \.rawKey) { track in
                trackSidebarRow(track)
            }

            Spacer()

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

    private func trackSidebarRow(_ track: MumboTrackKey) -> some View {
        let isSelected = selectedTrack == track
        let count = rackManager.plugins(for: track.rawKey).count

        return Button {
            selectedTrack = track
        } label: {
            HStack(spacing: 10) {
                Text(track.shortBadge)
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(width: 34, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isSelected ? Color.white.opacity(0.92) : Color.accentColor.opacity(0.18))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(track.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if count > 0 {
                            Text("\(count)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.14)))
                        }
                    }
                    Text(track.displaySubtitle)
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor : Color.clear)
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
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.1))
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        VStack(spacing: 0) {
            if rackManager.isSafeModeActive {
                safeModeBanner
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    trackSendsCard
                    meterStrip
                    pluginChainCard
                }
                .padding(16)
            }

            Divider()

            presetBar
        }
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
            } else if selectedTrack == .sidetone {
                Label(
                    "Sidetone Track only receives audio sends from Input Track and cannot emit sends.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Label(
                    "\(selectedTrack.displayTitle) is a post-mix output bus. It cannot emit sends and never double-mixes upstream audio sends.",
                    systemImage: "shield.checkered"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if let sendError = rackManager.lastSendError {
                Text(sendError)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .modifier(GlassEffectModifier(cornerRadius: 12))
    }

    private func sendTargetChip(destination: MumboTrackKey, allowedModes: [TrackSendMode]) -> some View {
        let activeRoute = rackManager.outgoingSends(from: MumboTrackKey.input.rawKey)
            .first { $0.destinationKey == destination.rawKey }
        let isEnabled = activeRoute != nil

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
                        Text(activeRoute.mode == .audio ? "Audio" : "Sidechain")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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
                level: max(meterSnapshot.inputRMS, meterSnapshot.inputPeak),
                activeCount: meterSnapshot.activeInputPlugins
            )
            trackMeter(
                label: "MON",
                level: max(meterSnapshot.sidetoneRMS, meterSnapshot.sidetonePeak),
                activeCount: meterSnapshot.activeSidetonePlugins
            )
            trackMeter(
                label: "M1",
                level: max(meterSnapshot.outputRMS, meterSnapshot.outputPeak),
                activeCount: meterSnapshot.activeMasterPlugins
            )
            trackMeter(
                label: "M2",
                level: max(meterSnapshot.masterBus2RMS, meterSnapshot.masterBus2Peak),
                activeCount: meterSnapshot.activeMasterBus2Plugins
            )
        }
        .padding(12)
        .modifier(GlassEffectModifier(cornerRadius: 12))
    }

    private func trackMeter(label: String, level: Float, activeCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption2.weight(.bold).monospaced())
                Spacer()
                Text("\(activeCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            AudioBarView(level: level, lower: 0.08, upper: 0.25, height: 10)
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
        .modifier(GlassEffectModifier(cornerRadius: 12))
    }

    private func pluginSlotRow(index: Int, plugin: MumboTrackPlugin) -> some View {
        let isAutoBypassed = rackManager.autoBypassedPluginIDs.contains(plugin.id)
        let loadError = rackManager.lastLoadErrorByPlugin[plugin.id]

        return HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)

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
                    Label("Restore Previous Chain", systemImage: "arrow.uturn.backward")
                }
                .disabled(!canRestorePrevious)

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
