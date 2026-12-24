import MumboCore
import SwiftUI

/// Audio device, metering, and transmit mode settings sheet/popover.
public struct AudioSettingsView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @Environment(\.dismiss) private var dismiss
    @State private var pendingVADToken: MumboAudioPreserveToken?
    @State private var isSheetVisible = false

    public init(store: MumboSessionStore, preferences: MumboPreferencesStore? = nil) {
        self.store = store
        self.preferences = preferences ?? store.preferences
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Quick Controls") {
                    HStack(spacing: 12) {
                        Button {
                            InteractionFeedback.action()
                            Task { await store.toggleMute() }
                        } label: {
                            Label(
                                store.isMuted ? "Unmute" : "Mute",
                                systemImage: store.isMuted ? "mic.slash.fill" : "mic.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(store.isMuted ? .orange : .primary)

                        Button {
                            InteractionFeedback.action()
                            Task { await store.toggleDeafen() }
                        } label: {
                            Label(
                                store.isDeafened ? "Undeafen" : "Deafen",
                                systemImage: store.isDeafened ? "speaker.slash.fill" : "speaker.wave.2.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(store.isDeafened ? .red : .primary)
                    }
                }

                Section("Microphone Level") {
                    VStack(alignment: .leading, spacing: 6) {
                        AudioBarView(
                            level: store.localAudioLevel,
                            lower: preferences.vadLowerThreshold,
                            upper: preferences.vadUpperThreshold,
                            height: 22
                        )
                        HStack {
                            Text(store.isMuted ? "Muted" : "Live input")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((Double(store.localAudioLevel) * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Text("Input Mic Gain")
                            .font(.caption)
                        Slider(
                            value: $preferences.inputMicGainPercent,
                            in: MumboMicGainLimiter.minPercent...MumboMicGainLimiter.maxPercent,
                            step: 5
                        )
                        Text("\(Int(preferences.inputMicGainPercent.rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 44, alignment: .trailing)
                    }
                    if preferences.inputMicGainPercent > 100.0 {
                        Text("Soft limiter protects output above 90% peak when mic gain exceeds 100%.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Audio Devices") {
                    if store.inputDevices.isEmpty {
                        LabeledContent("Input (Microphone)") {
                            Text("System Default")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Picker(
                            "Input (Microphone)",
                            selection: Binding(
                                get: { store.selectedInputDeviceID ?? store.inputDevices.first?.id ?? "" },
                                set: { newID in
                                    Task { await store.selectInputDevice(id: newID) }
                                }
                            )
                        ) {
                            ForEach(store.inputDevices) { device in
                                Text(device.isDefault ? "\(device.name) (Default)" : device.name)
                                    .tag(device.id)
                            }
                        }
                    }

                    if store.outputDevices.isEmpty {
                        LabeledContent("Output (Speaker)") {
                            Text("System Default")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Picker(
                            "Output (Speaker)",
                            selection: Binding(
                                get: { store.selectedOutputDeviceID ?? store.outputDevices.first?.id ?? "" },
                                set: { newID in
                                    Task { await store.selectOutputDevice(id: newID) }
                                }
                            )
                        ) {
                            ForEach(store.outputDevices) { device in
                                Text(device.isDefault ? "\(device.name) (Default)" : device.name)
                                    .tag(device.id)
                            }
                        }
                    }

                    if store.activeChannelID == nil {
                        Text("Join a voice channel to populate LiveKit audio devices and live metering.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    #if os(macOS)
                    let channelCount = max(1, store.selectedInputDeviceChannelCount)
                    Picker(
                        "Input Channel Mapping",
                        selection: Binding(
                            get: { preferences.inputChannelMapping.mode },
                            set: { newMode in
                                var next = preferences.inputChannelMapping
                                next.mode = newMode
                                preferences.inputChannelMapping = next.clamped(forDeviceChannelCount: channelCount)
                            }
                        )
                    ) {
                        ForEach(MumboInputChannelMappingMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if preferences.inputChannelMapping.mode == .mono {
                        Picker(
                            "Mono Channel",
                            selection: Binding(
                                get: {
                                    MumboInputChannelMapping.clampIndex(
                                        preferences.inputChannelMapping.monoChannel,
                                        deviceChannelCount: channelCount
                                    )
                                },
                                set: { newCh in
                                    var next = preferences.inputChannelMapping
                                    next.monoChannel = newCh
                                    preferences.inputChannelMapping = next.clamped(forDeviceChannelCount: channelCount)
                                }
                            )
                        ) {
                            ForEach(1...channelCount, id: \.self) { ch in
                                Text("Channel \(ch)").tag(ch)
                            }
                        }
                    } else if preferences.inputChannelMapping.mode == .stereoPair {
                        Picker(
                            "Left Channel",
                            selection: Binding(
                                get: {
                                    MumboInputChannelMapping.clampIndex(
                                        preferences.inputChannelMapping.stereoLeftChannel,
                                        deviceChannelCount: channelCount
                                    )
                                },
                                set: { newCh in
                                    var next = preferences.inputChannelMapping
                                    next.stereoLeftChannel = newCh
                                    preferences.inputChannelMapping = next.clamped(forDeviceChannelCount: channelCount)
                                }
                            )
                        ) {
                            ForEach(1...channelCount, id: \.self) { ch in
                                Text("Channel \(ch)").tag(ch)
                            }
                        }
                        Picker(
                            "Right Channel",
                            selection: Binding(
                                get: {
                                    MumboInputChannelMapping.clampIndex(
                                        preferences.inputChannelMapping.stereoRightChannel,
                                        deviceChannelCount: channelCount
                                    )
                                },
                                set: { newCh in
                                    var next = preferences.inputChannelMapping
                                    next.stereoRightChannel = newCh
                                    preferences.inputChannelMapping = next.clamped(forDeviceChannelCount: channelCount)
                                }
                            )
                        ) {
                            ForEach(1...channelCount, id: \.self) { ch in
                                Text("Channel \(ch)").tag(ch)
                            }
                        }
                    }

                    if preferences.inputChannelMapping.mode != .stereoMix {
                        Text("Detected \(channelCount) input channel\(channelCount == 1 ? "" : "s"). Out-of-range selections clamp automatically when switching devices.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    #endif

                    LabeledContent("Sample Rate") {
                        Text("\(MumboPreferencesStore.lockedSampleRateHz / 1000) kHz (locked)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Output") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Output Volume")
                            Spacer()
                            Text("\(Int((preferences.globalOutputVolume * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(
                                    MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(preferences.globalOutputVolume)
                                        ? Color.accentColor
                                        : .secondary
                                )
                            if !MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(preferences.globalOutputVolume) {
                                Button("Reset") {
                                    preferences.globalOutputVolume = MumboPreferencesStore.globalOutputVolumeDefault
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                        Slider(
                            value: $preferences.globalOutputVolume,
                            in: MumboPreferencesStore.globalOutputVolumeRange
                        )
                        Text("Snaps automatically to 100% (±2.5% detent).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    #if os(iOS)
                    Toggle("Speakerphone", isOn: $preferences.speakerOutputPreferred)
                    Text("Prefers the built-in speaker over the earpiece receiver when no external route is active.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif
                }

                Section("Transmit Mode") {
                    Picker("Mode", selection: $store.transmitMode) {
                        Text("Voice Activity").tag(MumboTransmitMode.vad)
                        Text("Push to Talk").tag(MumboTransmitMode.ptt)
                        Text("Continuous").tag(MumboTransmitMode.continuous)
                    }
                    .pickerStyle(.segmented)

                    if store.transmitMode == .vad {
                        HStack {
                            Text("Silence Hold")
                                .font(.caption)
                            Slider(
                                value: Binding(
                                    get: { Double(preferences.vadSilenceHoldMs) },
                                    set: { preferences.vadSilenceHoldMs = MumboVADConfiguration.snapSilenceHoldMs(Int($0.rounded())) }
                                ),
                                in: Double(MumboVADConfiguration.silenceHoldRangeMs.lowerBound)...Double(MumboVADConfiguration.silenceHoldRangeMs.upperBound),
                                step: Double(MumboVADConfiguration.silenceHoldStepMs)
                            )
                            Text("\(preferences.vadSilenceHoldMs) ms")
                                .font(.caption.monospacedDigit())
                                .frame(width: 50, alignment: .trailing)
                        }

                        Button {
                            InteractionFeedback.action()
                            let token = store.beginVADOnboardingHandoff()
                            store.releaseAudioLease(.inputSettings)
                            pendingVADToken = token
                        } label: {
                            Label("Show VAD Tutorial Again", systemImage: "waveform.badge.mic")
                        }
                    } else if store.transmitMode == .ptt {
                        Toggle("Show Floating PTT Button", isOn: $store.showPTTButton)
                        #if os(macOS)
                        Text("Hold the configured PTT hotkey while Mumbo is focused (in-app only) to transmit when connected to a voice channel.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        #endif
                    } else if store.transmitMode == .continuous {
                        Text("Continuous mode transmits whenever you are unmuted and not deafened.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Sidetone") {
                    Toggle("Enable Sidetone", isOn: $preferences.sidetoneEnabled)
                    if preferences.sidetoneEnabled {
                        HStack {
                            Text("Sidetone Volume")
                                .font(.caption)
                            Slider(value: $preferences.sidetoneVolumePercent, in: 0.0...100.0, step: 5.0)
                            Text("\(Int(preferences.sidetoneVolumePercent.rounded()))%")
                                .font(.caption.monospacedDigit())
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }

                Section("Audio Loopback Test") {
                    AudioLoopbackSectionView(store: store, preferences: preferences)
                }

                Section("Priority Speaker Ducking") {
                    Toggle("Duck Others When Priority Speaker Talks", isOn: $preferences.prioritySpeakerDuckingEnabled)

                    if preferences.prioritySpeakerDuckingEnabled {
                        HStack {
                            Text("Duck Level")
                                .font(.caption)
                            Slider(value: $preferences.prioritySpeakerDuckFactor, in: 0.0...1.0, step: 0.05)
                            Text("\(Int((preferences.prioritySpeakerDuckFactor * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .frame(width: 40, alignment: .trailing)
                        }
                        Text(duckingDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 400)
            #endif
            .navigationTitle("Audio Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                isSheetVisible = true
                if store.selectedInputDeviceChannelCount > 0 {
                    preferences.clampInputChannelMapping(forDeviceChannelCount: store.selectedInputDeviceChannelCount)
                }
                try? store.acquireAudioLease(.inputSettings)
            }
            .onChange(of: store.selectedInputDeviceID) { _, _ in
                if store.selectedInputDeviceChannelCount > 0 {
                    preferences.clampInputChannelMapping(forDeviceChannelCount: store.selectedInputDeviceChannelCount)
                }
            }
            .onDisappear {
                isSheetVisible = false
                store.releaseAudioLease(.inputSettings)
            }
            .sheet(item: $pendingVADToken, onDismiss: {
                if isSheetVisible {
                    try? store.acquireAudioLease(.inputSettings)
                }
            }) { token in
                VADOnboardingView(
                    store: store,
                    preferences: preferences,
                    preserveToken: token
                )
            }
        }
    }

    private var duckingDescription: String {
        let factor = preferences.prioritySpeakerDuckFactor
        let dbText: String = {
            if factor <= 0.001 { return "mute" }
            if factor >= 0.999 { return "0 dB" }
            let db = 20.0 * log10(factor)
            return String(format: "%.0f dB", db)
        }()
        return "Smoothly lowers non-priority remote participants (~40 ms attack, ~350 ms release, \(dbText)). Locally muted priority speakers do not trigger ducking."
    }
}
