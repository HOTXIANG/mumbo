import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

public extension MumboColorSchemeOption {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Unified Preferences view (Audio, Audio Rack, Account, Appearance, About).
public struct PreferencesView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager

    @State private var showingMixer = false
    @State private var showingLogoutConfirmation = false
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

            accountTab
                .tabItem { Label("Account", systemImage: "person.crop.circle") }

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
        .alert("Log Out & Clear Credentials?", isPresented: $showingLogoutConfirmation) {
            Button("Log Out", role: .destructive) {
                Task { await store.logoutAndClearCredentials() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This revokes your active refresh token on the server and removes all stored Keychain credentials for this server.")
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
                    #if os(macOS)
                    PTTKeyRecorderRow(binding: $preferences.pttBinding)
                    PTTPermissionGuidanceBanner()
                    #else
                    Picker("PTT Hotkey", selection: $preferences.pttHotkeyCode) {
                        ForEach(MumboPTTHotkeyOption.allCases) { option in
                            Text(option.displayName).tag(option.rawValue)
                        }
                    }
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

    private var accountTab: some View {
        Form {
            Section("Identity") {
                if let identity = store.resolvedIdentity {
                    LabeledContent("Type") {
                        HStack(spacing: 6) {
                            Text(identity.identityTypeLabel)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    (identity.isGuest ? Color.secondary : Color.accentColor).opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(identity.isGuest ? Color.secondary : Color.accentColor)
                            Text("(\(identity.providerLabel))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("User ID") {
                        Text(identity.userID)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    LabeledContent("Display Name") {
                        Text(identity.displayName)
                    }
                    if let username = identity.username, !username.isEmpty {
                        LabeledContent("Username") {
                            Text("@\(username)")
                                .font(.caption.monospaced())
                        }
                    }
                    LabeledContent("Roles") {
                        if identity.roles.isEmpty {
                            Text("None")
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 4) {
                                ForEach(identity.roles, id: \.self) { role in
                                    Text(role)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                    }
                    LabeledContent("Server Scope") {
                        Text(identity.canonicalServerURL)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text("Connect to a server or sign in to inspect your resolved identity.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Secure Storage") {
                LabeledContent("Vault") {
                    Text("Keychain (This Device Only)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Status") {
                    if store.isCredentialStoreLocked {
                        Label("Locked — reconnect paused", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if store.hasStoredAuthSession {
                        Label("Credentials Stored", systemImage: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text("No stored session")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button(role: .destructive) {
                    showingLogoutConfirmation = true
                } label: {
                    Label("Log Out & Clear Credentials", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .disabled(store.resolvedIdentity == nil && !store.isConnectedToServer)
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

#if os(macOS)
/// Interactive macOS Push-to-Talk binding recorder supporting arbitrary keys (with modifiers),
/// standalone modifier keys, and mouse side/extra buttons with inline conflict validation.
private struct PTTKeyRecorderRow: View {
    @Binding var binding: MumboPTTBinding

    @State private var recorder = MumboPTTKeyRecorderState()
    @State private var localMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("PTT Binding")
                Spacer()

                Text(recorder.phase == .recording ? recordingPrompt : binding.displayName)
                    .font(.system(.callout, design: .rounded).weight(.medium))
                    .foregroundStyle(recorder.phase == .recording ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(recorder.phase == .recording ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                recorder.phase == .recording ? Color.accentColor : Color.secondary.opacity(0.28),
                                lineWidth: recorder.phase == .recording ? 1.5 : 1
                            )
                    )
                    .accessibilityLabel("Current Push to Talk binding: \(binding.displayName)")

                if recorder.phase == .recording {
                    Button("Cancel") {
                        stopRecording()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("Record") {
                        startRecording()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityHint("Press a key, modifier, or mouse side button to bind Push to Talk")

                    Menu("Presets") {
                        ForEach(MumboPTTHotkeyOption.allCases) { option in
                            Button(option.displayName) {
                                let next = MumboPTTBinding.fromLegacyKeyCode(option.rawValue)
                                recorder.clearError()
                                binding = next
                            }
                        }
                        Divider()
                        Button("Mouse 4 (Back)") {
                            recorder.clearError()
                            binding = MumboPTTBinding(kind: .mouseButton, code: 3)
                        }
                        Button("Mouse 5 (Forward)") {
                            recorder.clearError()
                            binding = MumboPTTBinding(kind: .mouseButton, code: 4)
                        }
                    }
                    .controlSize(.small)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            if recorder.phase == .recording {
                Text("Press any key combination, tap a modifier key, or click a side mouse button. Press Escape to cancel.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Supports keyboard keys, modifiers (left/right), and side mouse buttons.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = recorder.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var recordingPrompt: String {
        if !recorder.activeModifiers.isEmpty {
            return "\(recorder.activeModifiers.symbolPrefix)…"
        }
        return "Press key…"
    }

    private func startRecording() {
        recorder.startRecording()
        guard localMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            guard recorder.phase == .recording else { return event }
            if let normalized = MacOSPTTEventConverter.inputEvent(from: event) {
                if let committed = recorder.handleEvent(normalized) {
                    binding = committed
                    stopRecording()
                } else if recorder.phase == .idle {
                    // User cancelled with Escape.
                    stopRecording()
                }
                return nil
            }
            return event
        }
    }

    private func stopRecording() {
        recorder.cancelRecording()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}

/// Surfaces macOS Input Monitoring permission state with clear fallback status and recovery actions.
private struct PTTPermissionGuidanceBanner: View {
    @State private var permissionStatus: MumboPTTPermissionStatus = MacOSInputMonitoringPermissions.currentStatus()
    @State private var activeObserver: NSObjectProtocol?

    var body: some View {
        Group {
            if permissionStatus == .granted {
                Label("Global Push-to-Talk active — works while Mumbo is unfocused.", systemImage: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Global PTT requires Input Monitoring permission")
                                .font(.caption.weight(.semibold))
                            Text("Currently falling back to in-app window monitoring (works only while Mumbo is focused).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Button("Request Permission") {
                            _ = MacOSInputMonitoringPermissions.requestAccess()
                            permissionStatus = MacOSInputMonitoringPermissions.currentStatus()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("Open System Settings") {
                            MacOSInputMonitoringPermissions.openInputMonitoringSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Retry") {
                            permissionStatus = MacOSInputMonitoringPermissions.currentStatus()
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
                )
            }
        }
        .onAppear {
            permissionStatus = MacOSInputMonitoringPermissions.currentStatus()
            guard activeObserver == nil else { return }
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    permissionStatus = MacOSInputMonitoringPermissions.currentStatus()
                }
            }
        }
        .onDisappear {
            if let activeObserver {
                NotificationCenter.default.removeObserver(activeObserver)
                self.activeObserver = nil
            }
        }
    }
}
#endif
