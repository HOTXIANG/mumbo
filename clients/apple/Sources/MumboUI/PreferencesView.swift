import MumboCore
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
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

/// Pure-Foundation plain-text document used by SwiftUI `.fileExporter` for
/// redacted diagnostics export without invoking external archiver subprocesses.
public struct MumboPlainTextExportDocument: FileDocument, Sendable {
    public static var readableContentTypes: [UTType] { [.plainText] }

    public var text: String

    public init(text: String) {
        self.text = text
    }

    public init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let decoded = String(data: data, encoding: .utf8) {
            self.text = decoded
        } else {
            self.text = ""
        }
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Platform-safe summary of `UNAuthorizationStatus`.
public enum MumboNotificationAuthorizationState: String, Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case provisional
    case unavailable

    public var displayLabel: String {
        switch self {
        case .notDetermined: return "Not Requested"
        case .authorized: return "Authorized"
        case .denied: return "Denied"
        case .provisional: return "Provisional"
        case .unavailable: return "Unavailable"
        }
    }
}

/// Identifiers for tabs/destinations inside `PreferencesView`.
public enum MumboPreferencesTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case profile
    case audio
    case rack
    case account
    case appearance
    case notifications
    case logging
    case advanced
    case about

    public var id: String { rawValue }
}

/// Unified Preferences view (Profile, Audio, Audio Rack, Account, Appearance, Notifications, Logging, Advanced, About).
public struct PreferencesView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    private let logBuffer: MumboDiagnosticsLogBuffer
    private let startupCrashGuard: MumboStartupCrashGuard
    private let crashBreadcrumbRecorder: MumboCrashBreadcrumbRecorder
    private let externalSelectedTab: Binding<MumboPreferencesTab>?
    private let externalUpdateService: AppUpdateService?
    private let onOpenAudioMixer: (() -> Void)?

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mumboUpdateService) private var environmentUpdateService
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var internalSelectedTab: MumboPreferencesTab
    @State private var iosNavigationPath: [MumboPreferencesTab]
    @State private var isAudioTabVisible = false
    @State private var audioPermissionErrorMessage: String?
    @State private var showingE2EESettings = false
    @State private var showingTTSSettings = false
    @State private var showingAccountAuth = false
    @State private var showingLogoutConfirmation = false
    @State private var pendingVADToken: MumboAudioPreserveToken?
    @State private var notificationAuthState: MumboNotificationAuthorizationState = .notDetermined
    @State private var viewerMinLevel: MumboLogLevel = .verbose
    @State private var viewerCategory: MumboLogCategory? = nil
    @State private var logEntries: [MumboLogEntry] = []
    @State private var showingLogExporter = false
    @State private var exportDocument = MumboPlainTextExportDocument(text: "")
    @State private var exportStatusMessage: String?
    @State private var showingApacheLicense = false
    @State private var showingThirdPartyNotices = false

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore,
        rackManager: AudioPluginRackManager,
        logBuffer: MumboDiagnosticsLogBuffer = .shared,
        startupCrashGuard: MumboStartupCrashGuard = .shared,
        crashBreadcrumbRecorder: MumboCrashBreadcrumbRecorder = .shared,
        initialTab: MumboPreferencesTab = .profile,
        selectedTab: Binding<MumboPreferencesTab>? = nil,
        updateService: AppUpdateService? = nil,
        onOpenAudioMixer: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.rackManager = rackManager
        self.logBuffer = logBuffer
        self.startupCrashGuard = startupCrashGuard
        self.crashBreadcrumbRecorder = crashBreadcrumbRecorder
        self.externalSelectedTab = selectedTab
        self.externalUpdateService = updateService
        self.onOpenAudioMixer = onOpenAudioMixer
        let resolvedInitial = selectedTab?.wrappedValue ?? initialTab
        self._internalSelectedTab = State(initialValue: resolvedInitial)
        self._iosNavigationPath = State(initialValue: resolvedInitial == .profile ? [] : [resolvedInitial])
    }

    private var selectedTabBinding: Binding<MumboPreferencesTab> {
        if let externalSelectedTab {
            return externalSelectedTab
        }
        return Binding(
            get: { internalSelectedTab },
            set: { internalSelectedTab = $0 }
        )
    }

    public static var appShortVersion: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false ? raw : nil) ?? "dev"
    }

    public static var appBuildNumber: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false ? raw : nil) ?? "0"
    }

    public static var appVersionSummary: String {
        "\(appShortVersion) (\(appBuildNumber))"
    }

    private static var currentPlatformLabel: String {
        #if os(macOS)
        return "macos"
        #elseif os(iOS)
        return "ios"
        #else
        return "apple"
        #endif
    }

    private static var canUseUserNotifications: Bool {
        MumboNotificationPresenter.isSystemNotificationCenterAvailable
    }

    public var body: some View {
        Group {
            #if os(macOS)
            TabView(selection: selectedTabBinding) {
                profileTab
                    .tabItem { Label(l10n("Profile"), systemImage: "person.crop.circle") }
                    .tag(MumboPreferencesTab.profile)

                audioTab
                    .tabItem { Label(l10n("Audio"), systemImage: "waveform") }
                    .tag(MumboPreferencesTab.audio)

                rackTab
                    .tabItem { Label(l10n("Audio Rack"), systemImage: "slider.horizontal.3") }
                    .tag(MumboPreferencesTab.rack)

                accountTab
                    .tabItem { Label(l10n("Account"), systemImage: "person.crop.circle") }
                    .tag(MumboPreferencesTab.account)

                appearanceTab
                    .tabItem { Label(l10n("Appearance"), systemImage: "paintbrush") }
                    .tag(MumboPreferencesTab.appearance)

                notificationsTab
                    .tabItem { Label(l10n("Notifications"), systemImage: "bell.badge") }
                    .tag(MumboPreferencesTab.notifications)

                loggingTab
                    .tabItem { Label(l10n("Logging"), systemImage: "doc.text.magnifyingglass") }
                    .tag(MumboPreferencesTab.logging)

                advancedTab
                    .tabItem { Label(l10n("Advanced"), systemImage: "gearshape.2") }
                    .tag(MumboPreferencesTab.advanced)

                aboutTab
                    .tabItem { Label(l10n("About"), systemImage: "info.circle") }
                    .tag(MumboPreferencesTab.about)
            }
            .frame(minWidth: 580, minHeight: 480)
            #else
            NavigationStack(path: $iosNavigationPath) {
                List {
                    NavigationLink(value: MumboPreferencesTab.profile) {
                        Label(l10n("Profile"), systemImage: "person.crop.circle")
                    }

                    NavigationLink(value: MumboPreferencesTab.audio) {
                        Label(l10n("Audio"), systemImage: "waveform")
                    }

                    NavigationLink(value: MumboPreferencesTab.rack) {
                        Label(l10n("Audio Rack"), systemImage: "slider.horizontal.3")
                    }

                    NavigationLink(value: MumboPreferencesTab.account) {
                        Label(l10n("Account"), systemImage: "person.crop.circle")
                    }

                    NavigationLink(value: MumboPreferencesTab.appearance) {
                        Label(l10n("Appearance"), systemImage: "paintbrush")
                    }

                    NavigationLink(value: MumboPreferencesTab.notifications) {
                        Label(l10n("Notifications"), systemImage: "bell.badge")
                    }

                    NavigationLink(value: MumboPreferencesTab.logging) {
                        Label(l10n("Logging"), systemImage: "doc.text.magnifyingglass")
                    }

                    NavigationLink(value: MumboPreferencesTab.advanced) {
                        Label(l10n("Advanced"), systemImage: "gearshape.2")
                    }

                    NavigationLink(value: MumboPreferencesTab.about) {
                        Label(l10n("About"), systemImage: "info.circle")
                    }
                }
                .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(l10n("Preferences"))
                .navigationDestination(for: MumboPreferencesTab.self) { tab in
                    iosTabDestination(for: tab)
                }
            }
            .onChange(of: selectedTabBinding.wrappedValue) { _, newTab in
                if newTab == .profile {
                    iosNavigationPath = []
                } else if iosNavigationPath.last != newTab {
                    iosNavigationPath = [newTab]
                }
            }
            #endif
        }
        .sheet(isPresented: $showingE2EESettings) {
            E2EESettingsSheet(store: store)
        }
        .sheet(isPresented: $showingAccountAuth) {
            AccountAuthSheet(store: store)
        }
        .sheet(item: $pendingVADToken, onDismiss: {
            if isAudioTabVisible {
                activateInputSettingsLease()
            }
        }) { token in
            VADOnboardingView(
                store: store,
                preferences: preferences,
                preserveToken: token
            )
        }
        .alert(l10n("Log Out & Clear Credentials?"), isPresented: $showingLogoutConfirmation) {
            Button(l10n("Log Out"), role: .destructive) {
                Task { await store.logoutAndClearCredentials() }
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("This revokes your active refresh token on the server and removes all stored Keychain credentials (including any remembered password) for this server."))
        }
        .fileExporter(
            isPresented: $showingLogExporter,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: "mumbo-diagnostics-redacted.txt"
        ) { result in
            switch result {
            case .success(let url):
                exportStatusMessage = "\(l10n("Exported to")) \(url.lastPathComponent)"
            case .failure(let error):
                exportStatusMessage = "\(l10n("Export failed")): \(error.localizedDescription)"
            }
        }
        .onAppear {
            store.bindPreferences(preferences)
            store.refreshAudioDevices()
            syncLoggingPolicyToBuffer()
            refreshLogEntries()
        }
        .task {
            await refreshNotificationAuthorizationStatus()
        }
        .onChange(of: preferences.defaultLogLevel) { _, _ in
            syncLoggingPolicyToBuffer()
            refreshLogEntries()
        }
        .onChange(of: preferences.logCategoryOverrides) { _, _ in
            syncLoggingPolicyToBuffer()
            refreshLogEntries()
        }
    }

    private var silenceHoldBinding: Binding<Double> {
        Binding(
            get: { Double(preferences.vadSilenceHoldMs) },
            set: { preferences.vadSilenceHoldMs = MumboVADConfiguration.snapSilenceHoldMs(Int($0.rounded())) }
        )
    }

    // MARK: - Profile

    private var profileTab: some View {
        SelfProfilePreferencesSection(store: store)
    }

    #if !os(macOS)
    @ViewBuilder
    private func iosTabDestination(for tab: MumboPreferencesTab) -> some View {
        switch tab {
        case .profile:
            profileTab.navigationTitle(l10n("Profile"))
        case .audio:
            audioTab.navigationTitle(l10n("Audio"))
        case .rack:
            rackTab.navigationTitle(l10n("Audio Rack"))
        case .account:
            accountTab.navigationTitle(l10n("Account"))
        case .appearance:
            appearanceTab.navigationTitle(l10n("Appearance"))
        case .notifications:
            notificationsTab.navigationTitle(l10n("Notifications"))
        case .logging:
            loggingTab.navigationTitle(l10n("Logging"))
        case .advanced:
            advancedTab.navigationTitle(l10n("Advanced"))
        case .about:
            aboutTab.navigationTitle(l10n("About"))
        }
    }
    #endif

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

    private var e2eeStatusTitle: String {
        switch store.e2eeStatus.state {
        case .active: return "Active (Encrypted)"
        case .keyMismatch: return "Key Mismatch"
        case .error: return "Error"
        case .disabled: return "Disabled"
        }
    }

    private var e2eeStatusColor: Color {
        switch store.e2eeStatus.state {
        case .active: return .green
        case .keyMismatch: return .orange
        case .error: return .red
        case .disabled: return .secondary
        }
    }

    // MARK: - Audio

    private var audioTab: some View {
        ScrollViewReader { scrollProxy in
            Form {
            Section("Audio Devices") {
                Picker(
                    "Input (Microphone)",
                    selection: Binding(
                        get: {
                            MumboAudioDevice.pickerSelection(
                                selectedID: store.selectedInputDeviceID,
                                in: store.inputDevices
                            )
                        },
                        set: { newID in
                            Task { await store.selectInputDevice(id: newID) }
                        }
                    )
                ) {
                    Text(MumboAudioDevice.systemDefaultDisplayLabel(devices: store.inputDevices))
                        .tag(MumboAudioDevice.systemDefaultID)
                    if !store.inputDevices.isEmpty {
                        Divider()
                        ForEach(store.inputDevices) { device in
                            Text(device.isDefault ? "\(device.name) (Default)" : device.name)
                                .tag(device.id)
                        }
                    }
                }

                Picker(
                    "Output (Speaker)",
                    selection: Binding(
                        get: {
                            MumboAudioDevice.pickerSelection(
                                selectedID: store.selectedOutputDeviceID,
                                in: store.outputDevices
                            )
                        },
                        set: { newID in
                            Task { await store.selectOutputDevice(id: newID) }
                        }
                    )
                ) {
                    Text(MumboAudioDevice.systemDefaultDisplayLabel(devices: store.outputDevices))
                        .tag(MumboAudioDevice.systemDefaultID)
                    if !store.outputDevices.isEmpty {
                        Divider()
                        ForEach(store.outputDevices) { device in
                            Text(device.isDefault ? "\(device.name) (Default)" : device.name)
                                .tag(device.id)
                        }
                    }
                }

                if store.inputDevices.isEmpty && store.outputDevices.isEmpty {
                    Text("No hardware audio devices detected. Following System Default automatically.")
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

            Section(l10n("Microphone Meter")) {
                if let audioPermissionErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(audioPermissionErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                PreferencesLiveInputMeterRow(
                    audioTelemetry: store.audioTelemetry,
                    lower: preferences.vadLowerThreshold,
                    upper: preferences.vadUpperThreshold,
                    statusLabel: microphoneMeterStatusLabel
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
                    Text(l10n("Silence Below"))
                        .font(.caption)
                    Slider(value: $preferences.vadLowerThreshold, in: 0.0...0.95)
                    Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: preferences.vadLowerThreshold)) (\(Int((preferences.vadLowerThreshold * 100).rounded()))%)")
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 96, alignment: .trailing)
                }
                HStack {
                    Text(l10n("Speech Above"))
                        .font(.caption)
                    Slider(value: $preferences.vadUpperThreshold, in: 0.05...1.0)
                    Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: preferences.vadUpperThreshold)) (\(Int((preferences.vadUpperThreshold * 100).rounded()))%)")
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 96, alignment: .trailing)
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
                    let token = store.beginVADOnboardingHandoff()
                    store.releaseAudioLease(.inputSettings)
                    pendingVADToken = token
                } label: {
                    Label("Show VAD Tutorial Again", systemImage: "waveform.badge.mic")
                }
            }

            Section(l10n("Transmit Mode")) {
                Picker(l10n("Mode"), selection: $preferences.transmitMode) {
                    Text(l10n("Voice Activity")).tag(MumboTransmitMode.vad)
                    Text(l10n("Push to Talk")).tag(MumboTransmitMode.ptt)
                    Text("Continuous").tag(MumboTransmitMode.continuous)
                }
                .pickerStyle(.segmented)

                if preferences.transmitMode == .ptt {
                    #if os(macOS)
                    PTTKeyRecorderRow(binding: $preferences.pttBinding)
                    PTTPermissionGuidanceBanner()
                    #else
                    Picker(l10n("PTT Hotkey"), selection: $preferences.pttHotkeyCode) {
                        ForEach(MumboPTTHotkeyOption.allCases) { option in
                            Text(option.displayName).tag(option.rawValue)
                        }
                    }
                    #endif

                    Toggle(l10n("Show Floating PTT Button"), isOn: $preferences.showPTTButton)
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
                Text("Prefers the built-in speaker over the earpiece receiver when no external route is active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif
            }

            DownlinkAudioModeSection(store: store, preferences: preferences)

            Section("Priority Speaker Ducking") {
                Toggle("Duck Others When Priority Speaker Talks", isOn: $preferences.prioritySpeakerDuckingEnabled)

                if preferences.prioritySpeakerDuckingEnabled {
                    HStack {
                        Text("Duck Level")
                            .font(.caption)
                        Slider(value: $preferences.prioritySpeakerDuckFactor, in: 0.0...1.0, step: 0.05)
                        Text("\(Int((preferences.prioritySpeakerDuckFactor * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .contentTransition(.numericText())
                            .frame(width: 40, alignment: .trailing)
                    }
                    .transition(MumboMotionTokens.disclosureTransition(reduceMotion: reduceMotion))
                    Text(duckingDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .animation(
                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                value: preferences.prioritySpeakerDuckingEnabled
            )

            Section("Sidetone") {
                Toggle("Enable Sidetone", isOn: $preferences.sidetoneEnabled)
                if preferences.sidetoneEnabled {
                    HStack {
                        Text("Sidetone Volume")
                            .font(.caption)
                        Slider(value: $preferences.sidetoneVolumePercent, in: 0.0...100.0, step: 5.0)
                        Text("\(Int(preferences.sidetoneVolumePercent.rounded()))%")
                            .font(.caption.monospacedDigit())
                            .contentTransition(.numericText())
                            .frame(width: 40, alignment: .trailing)
                    }
                    .transition(MumboMotionTokens.disclosureTransition(reduceMotion: reduceMotion))
                }
                Text("Preference is persisted for your local monitor level. Audible AU sidetone DSP bus routing is scheduled separately.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .animation(
                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                value: preferences.sidetoneEnabled
            )

            Section(l10n("Voice Processing")) {
                Picker("Audio Bitrate", selection: $preferences.audioBitrateBps) {
                    ForEach(preferences.selectableAudioBitrateTiersBps, id: \.self) { bps in
                        Text(MumboPreferencesStore.audioBitrateTierLabel(for: bps))
                            .tag(bps)
                    }
                }
                Text("48 kHz Opus (12–510 kbps). Changes update live while connected; channels with a lower policy ceiling cap the effective bitrate.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Toggle("Hi-Res Audio", isOn: $preferences.hiResAudioEnabled)
                if preferences.hiResAudioEnabled {
                    Text("Enables stereo 48 kHz, DTX off (TF_NO_DTX), RED & in-band FEC on, and bypasses voice AEC/NS/AGC. Pair with 256–510 kbps for full fidelity.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .transition(MumboMotionTokens.disclosureTransition(reduceMotion: reduceMotion))
                }

                Toggle(l10n("Echo Cancellation / Noise Suppression"), isOn: $preferences.voiceProcessingEnabled)
                    .disabled(preferences.hiResAudioEnabled)
                if preferences.hiResAudioEnabled {
                    Text("Bypassed automatically while Hi-Res Audio is enabled.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }

                #if os(macOS)
                Toggle(l10n("Non-Ducking Desktop Voice Mode"), isOn: $preferences.nonDuckingVoiceModeEnabled)
                    .disabled(preferences.hiResAudioEnabled || !preferences.voiceProcessingEnabled)
                    .id("non-ducking-voice-mode")
                Text(l10n(nonDuckingVoiceModeDescription))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .id(nonDuckingVoiceModeDescription)
                    .transition(.opacity)

                LabeledContent(l10n("Voice Processing Backend")) {
                    Text(l10n(audioProcessingBackendStatusLabel))
                        .font(.caption2)
                        .foregroundStyle(isUnexpectedPlatformVPIOActive ? Color.orange : Color.secondary)
                        .multilineTextAlignment(.trailing)
                        .id(audioProcessingBackendStatusLabel)
                        .transition(.opacity)
                }
                #endif

                Toggle("Auto Gain Control", isOn: $preferences.autoGainControlEnabled)
                    .disabled(isPostVADAGCBypassed)
                Text(autoGainControlDescription)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .id(autoGainControlDescription)
                    .transition(.opacity)
            }
            .animation(
                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                value: preferences.hiResAudioEnabled
            )
            .animation(
                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                value: preferences.nonDuckingVoiceModeEnabled
            )
            .animation(
                MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion),
                value: audioProcessingBackendStatusLabel
            )

            VoiceEnhancementSettingsSection(store: store, preferences: preferences)

            Section(l10n("Audio Loopback Test")) {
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
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .mumboUIReferenceScrollPreferencesVoiceProcessing)) { _ in
            guard ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1" else {
                return
            }
            scrollProxy.scrollTo("downlink-audio-mode", anchor: UnitPoint(x: 0.5, y: 0.16))
        }
        #endif
        #endif
        .onAppear {
            isAudioTabVisible = true
            store.refreshAudioDevices()
            if store.selectedInputDeviceChannelCount > 0 {
                preferences.clampInputChannelMapping(forDeviceChannelCount: store.selectedInputDeviceChannelCount)
            }
            activateInputSettingsLease()
        }
        .onChange(of: store.selectedInputDeviceID) { _, _ in
            if store.selectedInputDeviceChannelCount > 0 {
                preferences.clampInputChannelMapping(forDeviceChannelCount: store.selectedInputDeviceChannelCount)
            }
        }
        .onDisappear {
            isAudioTabVisible = false
            store.releaseAudioLease(.inputSettings)
        }
        }
    }

    private var isPostVADAGCBypassed: Bool {
        preferences.hiResAudioEnabled || store.voiceTransport.audioProcessingConfig.profile == .musicHiFi
    }

    private var autoGainControlDescription: String {
        if isPostVADAGCBypassed {
            return "Automatically bypassed in Music Hi-Fi / Hi-Res Audio mode to preserve dynamic range."
        }
        return "Applies speech-only gain leveling after the VAD gate so continuous speech never decays below threshold or pumps during silence."
    }

    private var nonDuckingVoiceModeDescription: String {
        if preferences.nonDuckingVoiceModeEnabled {
            return "Uses in-app WebRTC software AEC3 / noise suppression so other apps keep full volume. Turn off to use Apple system VPIO (ducks other apps)."
        }
        return "Uses Apple system Voice Processing I/O (VPIO). May duck other apps' audio (games, music, browsers) while in voice chat."
    }

    private var isUnexpectedPlatformVPIOActive: Bool {
        guard !isPostVADAGCBypassed,
              preferences.nonDuckingVoiceModeEnabled,
              let status = store.audioProcessingBackendStatus else {
            return false
        }
        return status.usesPlatformVPIO
    }

    private var audioProcessingBackendStatusLabel: String {
        Self.audioProcessingBackendStatusLabel(
            status: store.audioProcessingBackendStatus,
            isHiResOrMusicHiFi: isPostVADAGCBypassed,
            preferNonDuckingVoiceMode: preferences.nonDuckingVoiceModeEnabled
        )
    }

    static func audioProcessingBackendStatusLabel(
        status: AudioProcessingBackendStatus?,
        isHiResOrMusicHiFi: Bool,
        preferNonDuckingVoiceMode: Bool
    ) -> String {
        if isHiResOrMusicHiFi {
            return "Bypassed (Hi-Res / Music Hi-Fi)"
        }
        if let status {
            switch status.resolvedSummary {
            case .hybridSoftwareAndPlatform:
                return "Active backend: Hybrid (Software + Apple VPIO — may duck other apps)"
            case .platformVPIO:
                return "Active backend: Apple system VPIO (may duck other apps)"
            case .softwareAEC3:
                return "Active backend: WebRTC software AEC3 (non-ducking)"
            case .bypassed:
                return "Active backend: Processing bypassed"
            case .unknown:
                return "Active backend: Waiting for active capture"
            }
        }
        return preferNonDuckingVoiceMode
            ? "Configured: WebRTC software AEC3 (non-ducking when connected)"
            : "Configured: Apple system VPIO (may duck other apps when connected)"
    }

    private var microphoneMeterStatusLabel: String {
        Self.microphoneMeterStatusLabel(
            isLocalMonitorMode: store.audioSessionCoordinator.currentMode == .localMonitor,
            isSuppressed: store.isMuted || store.isDeafened || store.isServerMuted || store.isServerDeafened,
            isInputCaptureActive: store.isLocalInputCaptureActive
        )
    }

    static func microphoneMeterStatusLabel(
        isLocalMonitorMode: Bool,
        isSuppressed: Bool,
        isInputCaptureActive: Bool
    ) -> String {
        if isLocalMonitorMode {
            return "Local monitor (no uplink)"
        }
        if isSuppressed {
            return isInputCaptureActive
                ? "Muted · Local monitor (not sent)"
                : "Muted · Hardware mic stopped"
        }
        return "Live input"
    }

    private func activateInputSettingsLease() {
        switch store.microphonePermissionStatus {
        case .granted:
            do {
                try store.acquireAudioLease(.inputSettings)
                audioPermissionErrorMessage = nil
            } catch {
                audioPermissionErrorMessage = error.localizedDescription
            }
        case .denied:
            audioPermissionErrorMessage = "Microphone access is denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone for live metering."
        case .restricted:
            audioPermissionErrorMessage = "Microphone access is restricted by system policy. You can still adjust audio preferences manually."
        case .undetermined:
            audioPermissionErrorMessage = nil
            Task { @MainActor in
                do {
                    try await store.acquireAudioLeaseWithPermissionCheck(.inputSettings)
                    if !isAudioTabVisible {
                        store.releaseAudioLease(.inputSettings)
                        return
                    }
                    audioPermissionErrorMessage = nil
                } catch MumboAudioSessionError.microphonePermissionDenied {
                    if isAudioTabVisible {
                        audioPermissionErrorMessage = "Microphone access was denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone for live metering."
                    }
                } catch MumboAudioSessionError.microphonePermissionRestricted {
                    if isAudioTabVisible {
                        audioPermissionErrorMessage = "Microphone access is restricted by system policy. You can still adjust audio preferences manually."
                    }
                } catch {
                    if isAudioTabVisible {
                        audioPermissionErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func openStandaloneAudioMixer() {
        InteractionFeedback.action()
        #if os(macOS)
        openWindow(id: MumboWindowID.audioMixer)
        #else
        if let onOpenAudioMixer {
            onOpenAudioMixer()
        } else {
            NotificationCenter.default.post(name: .mumboOpenAudioMixer, object: nil)
            NotificationCenter.default.post(name: .mumboFocusMainWindow, object: nil)
        }
        #endif
    }

    // MARK: - Audio Rack

    private var rackTab: some View {
        Form {
            Section(l10n("Status")) {
                LabeledContent(l10n("Safe Mode")) {
                    Text(rackManager.isSafeModeActive ? l10n("Active (Bypassed)") : l10n("Off"))
                        .foregroundStyle(rackManager.isSafeModeActive ? .orange : .green)
                }
                LabeledContent(l10n("Input Plugins")) {
                    Text("\(rackManager.plugins(for: MumboTrackKey.input.rawKey).count)")
                }
                LabeledContent(l10n("Master Bus Plugins")) {
                    Text("\(rackManager.plugins(for: MumboTrackKey.masterBus.rawKey).count)")
                }
                LabeledContent(l10n("Saved Presets")) {
                    Text("\(rackManager.presets.count)")
                }
            }

            Section(l10n("Plugin Host")) {
                LabeledContent("Sample Rate") {
                    Text("\(MumboPreferencesStore.lockedSampleRateHz / 1000) kHz (locked)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Picker(l10n("Target Buffer Size"), selection: $preferences.pluginHostBufferFrames) {
                    ForEach(MumboPreferencesStore.supportedBufferFrameTiers, id: \.self) { tier in
                        Text(MumboPreferencesStore.bufferTierLabel(for: tier)).tag(tier)
                    }
                }

                Button {
                    openStandaloneAudioMixer()
                } label: {
                    Label(l10n("Open Audio Plugin Mixer…"), systemImage: "slider.horizontal.3")
                }

                if rackManager.isSafeModeActive {
                    Button(l10n("Exit Safe Mode")) {
                        Task { await rackManager.exitSafeMode() }
                    }
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    // MARK: - Account & Secure Storage

    private var accountTab: some View {
        Form {
            Section(l10n("Identity")) {
                if let identity = store.resolvedIdentity {
                    LabeledContent(l10n("Type")) {
                        HStack(spacing: 6) {
                            Text(l10n(identity.identityTypeLabel))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    (identity.isGuest ? Color.secondary : Color.accentColor).opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(identity.isGuest ? Color.secondary : Color.accentColor)
                            Text("(\(l10n(identity.providerLabel)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent(l10n("User ID")) {
                        Text(identity.userID)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    LabeledContent(l10n("Display Name")) {
                        Text(identity.preferredDisplayLabel)
                    }
                    if let handle = identity.preferredHandle {
                        LabeledContent(l10n("Username")) {
                            Text("@\(handle)")
                                .font(.caption.monospaced())
                        }
                    }
                    LabeledContent(l10n("Roles")) {
                        if identity.roles.isEmpty {
                            Text(l10n("None"))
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
                    LabeledContent(l10n("Server Scope")) {
                        Text(identity.canonicalServerURL)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text(l10n("Connect to a server or sign in to inspect your resolved identity."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(l10n("Secure Storage")) {
                LabeledContent(l10n("Vault")) {
                    Text(l10n("Keychain (This Device Only)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent(l10n("Status")) {
                    if store.isCredentialStoreLocked {
                        Label(l10n("Locked — reconnect paused"), systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if store.hasStoredAuthSession {
                        Label(l10n("Credentials Stored"), systemImage: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text(l10n("No stored session"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent(l10n("Remembered Password")) {
                    if store.hasRememberedPasswordForActiveServer {
                        Label(l10n("Saved in Keychain"), systemImage: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text(l10n("Not saved"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !store.isSignedInToServerAccount {
                    Button {
                        showingAccountAuth = true
                    } label: {
                        Label(l10n("Sign In / Create Account"), systemImage: "person.crop.circle.badge.plus")
                    }
                    .disabled(!store.isConnectedToServer)
                    if !store.isConnectedToServer {
                        Text(l10n("Connect to a server to sign in or create an account."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button(role: .destructive) {
                        showingLogoutConfirmation = true
                    } label: {
                        Label(l10n("Sign Out & Clear Credentials"), systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .accessibilityLabel(l10n("Sign Out & Clear Credentials"))
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    // MARK: - Appearance & Channels & OS Language

    private var appearanceTab: some View {
        Form {
            Section(l10n("Theme")) {
                Picker(l10n("Color Scheme"), selection: $preferences.colorSchemeOption) {
                    ForEach(MumboColorSchemeOption.allCases) { option in
                        Text(l10n(option.displayName)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section(l10n("Channels")) {
                Toggle(l10n("Show Hidden Channels"), isOn: $preferences.showHiddenChannels)
                Text(l10n("Reveal hidden channels in the channel tree when permitted by server policy."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(l10n("Language")) {
                Text(l10n("Mumbo uses your operating system's per-app language settings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    openSystemLanguageSettings()
                } label: {
                    Label(l10n("Open System Language Settings…"), systemImage: "globe")
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    // MARK: - Notifications

    private var notificationsTab: some View {
        Form {
            Section(l10n("System Permission")) {
                LabeledContent(l10n("OS Permission")) {
                    Text(l10n(notificationAuthState.displayLabel))
                        .foregroundStyle(notificationStatusColor)
                }

                Toggle(l10n("Enable Notifications"), isOn: $preferences.notificationsEnabled)
                    .onChange(of: preferences.notificationsEnabled) { _, enabled in
                        if enabled && notificationAuthState == .notDetermined {
                            Task { await requestNotificationPermissionIfNeeded() }
                        }
                    }

                if notificationAuthState == .notDetermined {
                    Button {
                        Task { await requestNotificationPermissionIfNeeded() }
                    } label: {
                        Label(l10n("Request Notification Permission"), systemImage: "bell.badge")
                    }
                } else if notificationAuthState == .denied {
                    Button {
                        openSystemNotificationSettings()
                    } label: {
                        Label(l10n("Open System Notification Settings…"), systemImage: "gear")
                    }
                }
            }

            Section(l10n("Event Notifications")) {
                Toggle(l10n("User Joined Channel"), isOn: $preferences.notificationPreferences.userJoinedChannel)
                Toggle(l10n("User Left Channel"), isOn: $preferences.notificationPreferences.userLeftChannel)
                Toggle(l10n("User Joined Server"), isOn: $preferences.notificationPreferences.userJoinedServer)
                Toggle(l10n("User Left Server"), isOn: $preferences.notificationPreferences.userLeftServer)
                Toggle(l10n("Channel Messages"), isOn: $preferences.notificationPreferences.channelMessage)
                Toggle(l10n("Direct Messages"), isOn: $preferences.notificationPreferences.directMessage)
                Toggle(l10n("Chat mention"), isOn: $preferences.notificationPreferences.chatMention)
                Toggle(l10n("Server Disconnected"), isOn: $preferences.notificationPreferences.serverDisconnected)
                Toggle(l10n("Muted or Deafened by Admin"), isOn: $preferences.notificationPreferences.mutedOrDeafenedByAdmin)
                Toggle(l10n("Hide Message Text in Notifications"), isOn: $preferences.notificationPreferences.hideMessageText)
                Text(l10n("Shows only the sender and conversation name in system notifications."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!preferences.notificationsEnabled)

            Section {
                Button(l10n("Reset Notification Defaults")) {
                    preferences.resetNotificationPreferences()
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var notificationStatusColor: Color {
        switch notificationAuthState {
        case .authorized, .provisional: return .green
        case .denied: return .red
        case .notDetermined: return .orange
        case .unavailable: return .secondary
        }
    }

    // MARK: - Logging & Redacted Diagnostics Export

    private var loggingTab: some View {
        Form {
            Section(l10n("Log Levels")) {
                Picker(l10n("Default Level"), selection: $preferences.defaultLogLevel) {
                    ForEach(MumboLogLevel.allCases) { level in
                        Text(l10n(level.displayName)).tag(level)
                    }
                }

                ForEach(MumboLogCategory.allCases) { category in
                    Picker(
                        l10n(category.displayName),
                        selection: Binding<MumboLogLevel?>(
                            get: { preferences.logCategoryOverrides[category] },
                            set: { preferences.setLogCategoryOverride($0, for: category) }
                        )
                    ) {
                        Text(l10n("Default")).tag(Optional<MumboLogLevel>.none)
                        ForEach(MumboLogLevel.allCases) { level in
                            Text(l10n(level.displayName)).tag(Optional<MumboLogLevel>.some(level))
                        }
                    }
                }

                Button(l10n("Reset to Defaults")) {
                    preferences.resetLoggingPreferences()
                    logBuffer.resetLocalPolicyOverrides()
                    refreshLogEntries()
                }
            }

            Section(l10n("Diagnostics Export")) {
                Text(l10n("Exported plain-text diagnostics automatically redact JWTs, passwords, refresh tokens, and secrets."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                RedactedDiagnosticsExportControls(
                    buildJSON: {
                        makeRedactedBundleJSON(minLevel: viewerMinLevel, category: viewerCategory)
                    },
                    onStatusChange: { exportStatusMessage = $0 }
                )

                HStack(spacing: 12) {
                    Button {
                        exportDocument = MumboPlainTextExportDocument(text: makeRedactedPlainTextExport())
                        showingLogExporter = true
                    } label: {
                        Label(l10n("Save Redacted Log…"), systemImage: "square.and.arrow.down")
                    }

                    ShareLink(
                        item: makeRedactedPlainTextExport(),
                        subject: Text(l10n("Mumbo Diagnostics Log"))
                    ) {
                        Label(l10n("Share…"), systemImage: "square.and.arrow.up")
                    }

                    Button {
                        copyRedactedLogToClipboard()
                    } label: {
                        Label(l10n("Copy"), systemImage: "doc.on.doc")
                    }
                }

                if let exportStatusMessage {
                    Text(exportStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(l10n("Log Viewer")) {
                HStack {
                    Picker(l10n("Min Level"), selection: $viewerMinLevel) {
                        ForEach(MumboLogLevel.allCases) { level in
                            Text(l10n(level.displayName)).tag(level)
                        }
                    }
                    .onChange(of: viewerMinLevel) { _, _ in
                        refreshLogEntries()
                    }

                    Picker(l10n("Category"), selection: $viewerCategory) {
                        Text(l10n("All")).tag(Optional<MumboLogCategory>.none)
                        ForEach(MumboLogCategory.allCases) { category in
                            Text(l10n(category.displayName)).tag(Optional<MumboLogCategory>.some(category))
                        }
                    }
                    .onChange(of: viewerCategory) { _, _ in
                        refreshLogEntries()
                    }
                }

                HStack {
                    Button {
                        refreshLogEntries()
                    } label: {
                        Label(l10n("Refresh"), systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        logBuffer.clear()
                        refreshLogEntries()
                    } label: {
                        Label(l10n("Clear"), systemImage: "trash")
                    }

                    Spacer()

                    Text("\(logEntries.count) \(l10n("entries"))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if logEntries.isEmpty {
                    Text(l10n("No log entries match the current filter."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(logEntries) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("#\(entry.sequenceID)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(entry.level.label.uppercased())
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(logLevelColor(entry.level))
                                        Text(entry.category.rawValue)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(entry.timestampISO8601)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Text(entry.message)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                }
                                .padding(.vertical, 3)
                                Divider()
                            }
                        }
                    }
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !logEntries.isEmpty)
                    .frame(minHeight: 140, maxHeight: 240)
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private func logLevelColor(_ level: MumboLogLevel) -> Color {
        switch level {
        case .verbose: return .secondary
        case .debug: return .blue
        case .info: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    // MARK: - Advanced Connection & Diagnostics

    private var advancedTab: some View {
        Form {
            Section(l10n("Connection")) {
                Toggle(l10n("Auto Reconnect"), isOn: $preferences.autoReconnectEnabled)
                Text(l10n("Automatically reconnect after transient network drops using Mumbo's fixed backoff schedule."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(l10n("Security & Encryption")) {
                LabeledContent("SFrame E2EE") {
                    Label(
                        e2eeStatusTitle,
                        systemImage: store.e2eeStatus.state == .active ? "lock.shield.fill" : "lock.open"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(e2eeStatusColor)
                }

                Button {
                    showingE2EESettings = true
                } label: {
                    Label("Configure SFrame E2EE…", systemImage: "lock.shield")
                }
            }

            Section(l10n("LiveStage & Screen Sharing")) {
                Toggle(l10n("Auto-watch live streams"), isOn: $preferences.autoWatchLiveStreams)
                Text(l10n("When disabled (default), entering a channel shows lightweight watch cards and does not download video until you click Watch."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker(l10n("Default Screen Share Preset"), selection: $preferences.defaultScreenSharePreset) {
                    ForEach(ScreenShareQualityPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
            }

            Section(l10n("Diagnostics")) {
                Toggle(l10n("Force TURN Relay"), isOn: $preferences.forceRelayEnabled)
                Text(l10n("Routes WebRTC media exclusively through TURN/TCP(TLS) relay (iceTransportPolicy: .relay). Takes effect on the next connection or reconnect."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    // MARK: - About & Licenses

    private var aboutTab: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    MumboLogoView(size: 76)
                    Text("Mumbo")
                        .font(.title2.bold())
                    Text(l10n("Native SwiftUI voice client powered by LiveKit"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("\(l10n("Version")) \(Self.appVersionSummary)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            if let resolvedUpdateService = externalUpdateService ?? environmentUpdateService {
                AboutUpdatesSettingsSection(
                    store: store,
                    preferences: preferences,
                    updateService: resolvedUpdateService
                )
            } else {
                FallbackAboutUpdatesSection(
                    store: store,
                    preferences: preferences,
                    currentVersion: Self.appShortVersion
                )
            }

            Section(l10n("Diagnostics")) {
                Text(l10n("Export a double-redacted diagnostic bundle containing version, safe-mode state, update status, optional crash summary, and recent logs. Secrets, tokens, query strings, DM bodies, and peer IDs are removed."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                RedactedDiagnosticsExportControls(
                    buildJSON: { makeRedactedBundleJSON() },
                    onStatusChange: { exportStatusMessage = $0 }
                )

                if let exportStatusMessage {
                    Text(exportStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(l10n("License & Notices")) {
                LabeledContent(l10n("License"), value: "Apache License 2.0")

                DisclosureGroup(l10n("Apache-2.0 License Text"), isExpanded: $showingApacheLicense) {
                    ScrollView {
                        Text(Self.apache2LicenseSummaryText)
                            .font(.caption2.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
                    .frame(minHeight: 120, maxHeight: 200)
                }

                DisclosureGroup(l10n("Third-Party Notices"), isExpanded: $showingThirdPartyNotices) {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("LiveKit Swift SDK")
                                .font(.caption.weight(.semibold))
                            Text("Apache License 2.0 — WebRTC media transport and LiveKit room signaling.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("NeoMumble UI Reference")
                                .font(.caption.weight(.semibold))
                            Text("Apache License 2.0 / BSD-3-Clause — Visual hierarchy and DAW audio plugin rack inspiration.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Swift Standard Library & Foundation")
                                .font(.caption.weight(.semibold))
                            Text("Apache License 2.0 with Runtime Library Exception.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    // MARK: - Helpers

    private func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    private func syncLoggingPolicyToBuffer() {
        logBuffer.applyLocalPreferences(
            defaultLevel: preferences.defaultLogLevel,
            categoryOverrides: preferences.logCategoryOverrides
        )
    }

    private func refreshLogEntries() {
        logEntries = logBuffer.entries(
            minLevel: viewerMinLevel,
            category: viewerCategory,
            limit: 200
        )
    }

    private func makeRedactedBundleJSON(
        minLevel: MumboLogLevel? = nil,
        category: MumboLogCategory? = nil
    ) -> String {
        MumboDiagnosticsBundleBuilder.makeBundleJSON(
            logBuffer: logBuffer,
            crashBreadcrumbRecorder: crashBreadcrumbRecorder,
            startupCrashGuard: startupCrashGuard,
            safeModeActive: rackManager.isSafeModeActive,
            updateService: externalUpdateService ?? environmentUpdateService,
            minLevel: minLevel,
            category: category,
            appVersion: Self.appShortVersion,
            buildNumber: Self.appBuildNumber
        )
    }

    private func makeRedactedPlainTextExport() -> String {
        let exporter = MumboDiagnosticsExporter(
            platform: Self.currentPlatformLabel,
            appVersion: Self.appVersionSummary
        )
        return logBuffer.exportPlainText(
            exporter: exporter,
            minLevel: viewerMinLevel,
            category: viewerCategory
        )
    }

    private func copyRedactedLogToClipboard() {
        let text = makeRedactedPlainTextExport()
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
        exportStatusMessage = l10n("Copied redacted log to clipboard.")
    }

    private func openSystemLanguageSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            openURL(url)
        }
        #endif
    }

    private func openSystemNotificationSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            openURL(url)
        }
        #endif
    }

    private func refreshNotificationAuthorizationStatus() async {
        guard Self.canUseUserNotifications else {
            notificationAuthState = .unavailable
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationAuthState = Self.mapAuthorizationStatus(settings.authorizationStatus)
    }

    private func requestNotificationPermissionIfNeeded() async {
        guard Self.canUseUserNotifications else {
            notificationAuthState = .unavailable
            return
        }
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let mapped = Self.mapAuthorizationStatus(settings.authorizationStatus)
            notificationAuthState = mapped
            if !granted && mapped == .denied {
                preferences.notificationsEnabled = false
            }
        } catch {
            notificationAuthState = .unavailable
        }
    }

    private static func mapAuthorizationStatus(_ status: UNAuthorizationStatus) -> MumboNotificationAuthorizationState {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .provisional:
            return .provisional
        #if os(iOS)
        case .ephemeral:
            return .provisional
        #endif
        @unknown default:
            return .unavailable
        }
    }

    private static let apache2LicenseSummaryText = """
    Apache License
    Version 2.0, January 2004
    https://www.apache.org/licenses/LICENSE-2.0

    Copyright Mumbo Contributors

    Licensed under the Apache License, Version 2.0 (the "License");
    you may not use this file except in compliance with the License.
    You may obtain a copy of the License at

        http://www.apache.org/licenses/LICENSE-2.0

    Unless required by applicable law or agreed to in writing, software
    distributed under the License is distributed on an "AS IS" BASIS,
    WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
    See the License for the specific language governing permissions and
    limitations under the License.
    """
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

private struct PreferencesLiveInputMeterRow: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let lower: Float
    let upper: Float
    let statusLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AudioBarView(
                level: audioTelemetry.localInputMonitorLevel,
                lower: lower,
                upper: upper,
                height: 20
            )
            HStack {
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: audioTelemetry.localInputMonitorLevel, showInfinityAtFloor: true)) (\(Int((Double(audioTelemetry.localInputMonitorLevel) * 100).rounded()))%)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}
