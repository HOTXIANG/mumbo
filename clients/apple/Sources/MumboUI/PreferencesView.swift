import MumboCore
import SwiftUI

public extension MumboColorSchemeOption {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Unified Preferences view (Audio, Audio Rack, Appearance, About).
public struct PreferencesView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager

    @State private var showingMixer = false
    @State private var showingTTSSettings = false
    @State private var pendingVADToken: MumboAudioPreserveToken?

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore,
        rackManager: AudioPluginRackManager
    ) {
        self.store = store
        self.preferences = preferences
        self.rackManager = rackManager
    }

    public var body: some View {
        TabView {
            audioTab
                .tabItem { Label("Audio", systemImage: "waveform") }

            rackTab
                .tabItem { Label("Audio Rack", systemImage: "slider.horizontal.3") }

            appearanceTab
                .tabItem { Label("Appearance", systemImage: "paintbrush") }

            aboutTab
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 540)
        #endif
        .sheet(isPresented: $showingMixer) {
            AudioPluginMixerView(rackManager: rackManager, store: store)
        }
        .sheet(item: $pendingVADToken) { token in
            VADOnboardingView(
                store: store,
                preferences: preferences,
                preserveToken: token
            )
        }
    }

    private var silenceHoldBinding: Binding<Double> {
        Binding(
            get: { Double(preferences.vadSilenceHoldMs) },
            set: { preferences.vadSilenceHoldMs = MumboVADConfiguration.snapSilenceHoldMs(Int($0.rounded())) }
        )
    }

    private var audioTab: some View {
        Form {
            Section("Microphone Meter") {
                AudioBarView(
                    level: store.localAudioLevel,
                    lower: preferences.vadLowerThreshold,
                    upper: preferences.vadUpperThreshold,
                    height: 20
                )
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
                    if abs(preferences.inputMicGainPercent - 100.0) > 0.5 {
                        Button("100%") {
                            preferences.inputMicGainPercent = 100.0
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                    }
                }
                if preferences.inputMicGainPercent > 100.0 {
                    Text("Soft-knee limiter protects output above 90% peak when mic gain exceeds 100%.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Silence Below")
                        .font(.caption)
                    Slider(value: $preferences.vadLowerThreshold, in: 0.0...0.95)
                    Text("\(Int((preferences.vadLowerThreshold * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                }
                HStack {
                    Text("Speech Above")
                        .font(.caption)
                    Slider(value: $preferences.vadUpperThreshold, in: 0.05...1.0)
                    Text("\(Int((preferences.vadUpperThreshold * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                }
                HStack {
                    Text("Silence Hold")
                        .font(.caption)
                    Slider(
                        value: silenceHoldBinding,
                        in: Double(MumboVADConfiguration.silenceHoldRangeMs.lowerBound)...Double(MumboVADConfiguration.silenceHoldRangeMs.upperBound),
                        step: Double(MumboVADConfiguration.silenceHoldStepMs)
                    )
                    Text("\(preferences.vadSilenceHoldMs) ms")
                        .font(.caption.monospacedDigit())
                        .frame(width: 50, alignment: .trailing)
                }
                Button {
                    InteractionFeedback.action()
                    pendingVADToken = store.beginVADOnboardingHandoff()
                } label: {
                    Label("Show VAD Tutorial Again", systemImage: "waveform.badge.mic")
                }
            }

            Section("Transmit Mode") {
                Picker("Mode", selection: $preferences.transmitMode) {
                    Text("Voice Activity").tag(MumboTransmitMode.vad)
                    Text("Push to Talk").tag(MumboTransmitMode.ptt)
                    Text("Continuous").tag(MumboTransmitMode.continuous)
                }
                .pickerStyle(.segmented)
                .onChange(of: preferences.transmitMode) { _, mode in
                    if store.transmitMode != mode {
                        store.transmitMode = mode
                    }
                }

                if preferences.transmitMode == .ptt {
                    Picker("PTT Hotkey", selection: $preferences.pttHotkeyCode) {
                        ForEach(MumboPTTHotkeyOption.allCases) { option in
                            Text(option.displayName).tag(option.rawValue)
                        }
                    }

                    #if os(macOS)
                    Text("PTT hotkey is in-app focus only and works while Mumbo is the active window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif

                    Toggle("Show Floating PTT Button", isOn: $preferences.showPTTButton)
                        .onChange(of: preferences.showPTTButton) { _, show in
                            store.showPTTButton = show
                        }
                } else if preferences.transmitMode == .continuous {
                    Text("Continuous mode transmits whenever you are unmuted and not deafened.")
                        .font(.caption)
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
                #endif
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
                Text("Preference is persisted for your local monitor level. Audible AU sidetone DSP bus routing is scheduled separately.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("Voice Processing") {
                Toggle("Echo Cancellation / Noise Suppression", isOn: $preferences.voiceProcessingEnabled)
            }

            Section("Audio Loopback Test") {
                AudioLoopbackSectionView(store: store, preferences: preferences)
            }

            Section("Experimental") {
                DisclosureGroup("TTS Voice Announcements", isExpanded: $showingTTSSettings) {
                    Toggle("Enable TTS Voice Announcements", isOn: $preferences.ttsEnabled)
                    Text("Experimental and off by default. Uses Apple Speech Synthesizer with audio-session safety; never activates the audio session while idle.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if preferences.ttsEnabled {
                        Toggle("Auto-Detect Language", isOn: $preferences.ttsAutoDetectLanguage)
                        ForEach(TTSEvent.allCases) { event in
                            Toggle(
                                event.displayName,
                                isOn: Binding(
                                    get: { preferences.isTTSEventEnabled(event) },
                                    set: { preferences.setTTSEvent(event, enabled: $0) }
                                )
                            )
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var rackTab: some View {
        Form {
            Section("Status") {
                LabeledContent("Safe Mode") {
                    Text(rackManager.isSafeModeActive ? "Active (Bypassed)" : "Off")
                        .foregroundStyle(rackManager.isSafeModeActive ? .orange : .green)
                }
                LabeledContent("Input Plugins") {
                    Text("\(rackManager.plugins(for: MumboTrackKey.input.rawKey).count)")
                }
                LabeledContent("Master Bus Plugins") {
                    Text("\(rackManager.plugins(for: MumboTrackKey.masterBus.rawKey).count)")
                }
                LabeledContent("Saved Presets") {
                    Text("\(rackManager.presets.count)")
                }
            }

            Section("Plugin Host") {
                LabeledContent("Sample Rate") {
                    Text("\(MumboPreferencesStore.lockedSampleRateHz / 1000) kHz (locked)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Picker("Target Buffer Size", selection: $preferences.pluginHostBufferFrames) {
                    ForEach(MumboPreferencesStore.supportedBufferFrameTiers, id: \.self) { tier in
                        Text(MumboPreferencesStore.bufferTierLabel(for: tier)).tag(tier)
                    }
                }

                Button {
                    showingMixer = true
                } label: {
                    Label("Open Audio Plugin Mixer…", systemImage: "slider.horizontal.3")
                }

                if rackManager.isSafeModeActive {
                    Button("Exit Safe Mode") {
                        Task { await rackManager.exitSafeMode() }
                    }
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var appearanceTab: some View {
        Form {
            Section("Theme") {
                Picker("Color Scheme", selection: $preferences.colorSchemeOption) {
                    ForEach(MumboColorSchemeOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var aboutTab: some View {
        VStack(spacing: 16) {
            MumboLogoView(size: 84)
            Text("Mumbo")
                .font(.title.bold())
            Text("Native SwiftUI voice client powered by LiveKit")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text("Licensed under Apache-2.0")
                    .font(.caption.weight(.medium))
                Text("UI & DAW Rack inspired by NeoMumble · Media transport by LiveKit Swift SDK")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
