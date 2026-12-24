import MumboCore
import MumboLiveKit
import MumboUI
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@main
struct MumboApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: MumboSessionStore = {
        let transport = LiveKitVoiceTransport()
        return MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: transport.audioSessionCoordinator
        )
    }()
    @StateObject private var preferences = MumboPreferencesStore()
    @StateObject private var rackManager = AudioPluginRackManager.shared

    @State private var didBootstrapRack = false
    @State private var pendingRecoveryContext: MumboAudioPluginStartupRecoveryContext?
    #if DEBUG
    @State private var debugMCPBridge: MumboClientMCPHTTPBridge?
    #endif

    init() {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        #endif
    }

    var body: some Scene {
        WindowGroup("Mumbo") {
            MumboWorkspaceView(store: store, preferences: preferences, rackManager: rackManager)
                .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 400)
                .onAppear {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    bootstrapAudioRackIfNeeded()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    rackManager.recordLifecycleState(.terminating)
                    Task { @MainActor in
                        await store.handleApplicationWillTerminate()
                    }
                }
                #else
                .onAppear {
                    bootstrapAudioRackIfNeeded()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    Task { @MainActor in
                        await store.handleApplicationWillTerminate()
                    }
                }
                #endif
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        rackManager.recordLifecycleState(.active)
                    case .inactive:
                        rackManager.recordLifecycleState(.inactive)
                    case .background:
                        rackManager.recordLifecycleState(.background)
                    @unknown default:
                        break
                    }
                }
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
        rackManager.onSyncTrackAudioUnitsWithMix = { trackKey, units, gains, ids, mixes in
            LiveKitAudioRackBridge.shared.syncTrack(
                trackKey: trackKey,
                audioUnits: units,
                stageGains: gains,
                pluginIDs: ids,
                mixes: mixes
            )
        }
        rackManager.onSyncSendRoutes = { routes in
            LiveKitAudioRackBridge.shared.syncRoutes(routes)
        }
        rackManager.onSyncSidechainDucking = { config in
            LiveKitAudioRackBridge.shared.syncDuckingConfig(config)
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

        #if DEBUG
        startDebugMCPBridgeIfEnabled()
        #endif
    }

    #if DEBUG
    private func startDebugMCPBridgeIfEnabled() {
        guard debugMCPBridge == nil else { return }
        let env = ProcessInfo.processInfo.environment
        if env["MUMBO_APPLE_MCP_DISABLED"] == "1" {
            return
        }
        let port = env["MUMBO_APPLE_MCP_PORT"].flatMap(UInt16.init) ?? 8081
        let controller = MumboSessionController(
            platform: "apple",
            apiClient: store.apiClient,
            transport: store.voiceTransport,
            channels: store.channels
        )
        controller.bind(to: store)
        controller.audioRackAdapter = LiveAudioRackMCPAdapter(rackManager: rackManager)
        let mcpServer = MumboClientMCPServer(session: controller)
        let bridge = MumboClientMCPHTTPBridge(server: mcpServer, port: port)
        debugMCPBridge = bridge
        Task {
            if let bound = try? await bridge.start() {
                let msg = "[Mumbo] DEBUG MCP bridge listening on http://127.0.0.1:\(bound)/mcp\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
        }
    }
    #endif
}

#if DEBUG
@MainActor
private final class LiveAudioRackMCPAdapter: MumboAudioRackMCPAdapter {
    private let rackManager: AudioPluginRackManager

    init(rackManager: AudioPluginRackManager) {
        self.rackManager = rackManager
    }

    func audioRackSnapshotJSON() -> JSONValue {
        let tracks = Dictionary(uniqueKeysWithValues: rackManager.pluginChainByTrack.map { key, plugins in
            (key, JSONValue.array(plugins.map { plugin in
                .object([
                    "id": .string(plugin.id),
                    "name": .string(plugin.name),
                    "bypassed": .bool(plugin.bypassed),
                    "stage_gain": .double(Double(plugin.stageGain))
                ])
            }))
        })
        return .object([
            "safe_mode": .bool(rackManager.isSafeModeActive),
            "preset_count": .int(rackManager.presets.count),
            "auto_bypassed_count": .int(rackManager.autoBypassedPluginIDs.count),
            "tracks": .object(tracks)
        ])
    }

    func configureAudioRack(args: [String: JSONValue]) throws -> JSONValue {
        if let safeMode = args["safe_mode"]?.boolValue {
            Task { await rackManager.initializeOnStartup(useSafeMode: safeMode) }
        }
        if let trackKey = args["track_key"]?.stringValue,
           let pluginID = args["plugin_id"]?.stringValue,
           var plugins = rackManager.pluginChainByTrack[trackKey],
           let idx = plugins.firstIndex(where: { $0.id == pluginID })
        {
            if let bypassed = args["bypassed"]?.boolValue {
                plugins[idx].bypassed = bypassed
            }
            if case let .double(gain) = args["stage_gain"] {
                plugins[idx].stageGain = Float(max(0.0, min(2.0, gain)))
            }
            rackManager.pluginChainByTrack[trackKey] = plugins
        }
        return audioRackSnapshotJSON()
    }
}
#endif
