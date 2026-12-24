import MumboCore
import MumboLiveKit
import MumboUI
import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct MumboApp: App {
    @StateObject private var store = MumboSessionStore(voiceTransport: LiveKitVoiceTransport())
    @StateObject private var preferences = MumboPreferencesStore()
    @StateObject private var rackManager = AudioPluginRackManager.shared

    @State private var didBootstrapRack = false
    @State private var pendingRecoveryContext: MumboAudioPluginStartupRecoveryContext?

    init() {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        #endif
    }

    var body: some Scene {
        WindowGroup("Mumbo") {
            MumboWorkspaceView(store: store, preferences: preferences, rackManager: rackManager)
                .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 400)
                .onAppear {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    bootstrapAudioRackIfNeeded()
                }
                #else
                .onAppear {
                    bootstrapAudioRackIfNeeded()
                }
                #endif
                .alert(
                    "Start Audio Rack in Safe Mode?",
                    isPresented: Binding(
                        get: { pendingRecoveryContext != nil },
                        set: { if !$0 { pendingRecoveryContext = nil } }
                    ),
                    presenting: pendingRecoveryContext
                ) { _ in
                    Button("Start in Safe Mode") {
                        pendingRecoveryContext = nil
                        Task { await rackManager.initializeOnStartup(useSafeMode: true) }
                    }
                    Button("Load Plugins Normally") {
                        pendingRecoveryContext = nil
                        Task { await rackManager.initializeOnStartup(useSafeMode: false) }
                    }
                } message: { context in
                    Text("The previous session exited unexpectedly while Audio Units were active on: \(context.pendingTrackKeys.joined(separator: ", ")).")
                }
        }
        #if os(macOS)
        .defaultSize(width: 1_100, height: 820)
        #endif
        #if os(macOS)
        Settings {
            PreferencesView(store: store, preferences: preferences, rackManager: rackManager)
                .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
        }
        #endif
    }

    private func bootstrapAudioRackIfNeeded() {
        guard !didBootstrapRack else { return }
        didBootstrapRack = true

        rackManager.onSyncTrackAudioUnits = { trackKey, units, gains, ids in
            LiveKitAudioRackBridge.shared.syncTrack(
                trackKey: trackKey,
                audioUnits: units,
                stageGains: gains,
                pluginIDs: ids
            )
        }
        rackManager.onSafeModeChanged = { enabled in
            LiveKitAudioRackBridge.shared.isSafeModeEnabled = enabled
        }
        LiveKitAudioRackBridge.shared.setAutoBypassHandler { trackKey, pluginID in
            Task { @MainActor in
                AudioPluginRackManager.shared.handleAutoBypass(trackKey: trackKey, pluginID: pluginID)
            }
        }

        let recovery = rackManager.startupRecoveryContext()
        if recovery.shouldOfferSafeMode {
            pendingRecoveryContext = recovery
        } else {
            Task { await rackManager.initializeOnStartup(useSafeMode: false) }
        }
    }
}
