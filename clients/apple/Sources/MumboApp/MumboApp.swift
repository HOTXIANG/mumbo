import MumboCore
import MumboLiveKit
import MumboUI
import SwiftUI
#if os(macOS)
import AppKit
import Combine
import Quartz
#elseif os(iOS)
import UIKit
#endif

extension LiveKitVideoViewFactory: LiveVideoViewProviding {}

@main
struct MumboApp: App {
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MumboMacAppDelegate.self) private var appDelegate
    #endif
    @StateObject private var store: MumboSessionStore
    private let videoViewProvider: any LiveVideoViewProviding
    #if os(iOS)
    private let voiceCallController: MumboVoiceCallController
    #endif
    @StateObject private var preferences: MumboPreferencesStore
    @StateObject private var updateService: AppUpdateService
    @StateObject private var rackManager: AudioPluginRackManager
    @State private var notificationPresenter = MumboNotificationPresenter()

    @State private var didBootstrapRack = false
    @State private var didBindNotifications = false
    @State private var didStartPeriodicUpdateChecks = false
    @State private var showingUpdateSheet = false
    @State private var settingsTab: MumboPreferencesTab = .profile
    @State private var pendingRecoveryContext: MumboSafeModeRecoveryContext?
    @State private var presentMandatoryUpdateAfterRecoveryDismiss = false
    @State private var stabilityTimerTask: Task<Void, Never>?
    private let startupCrashGuard = MumboStartupCrashGuard.shared
    private let crashBreadcrumbRecorder = MumboCrashBreadcrumbRecorder.shared
    private let initialCrashGuardSnapshot: MumboStartupCrashGuardSnapshot
    #if DEBUG
    @State private var debugMCPBridge: MumboClientMCPHTTPBridge?
    #endif
    #if os(macOS) && DEBUG
    // Coordination note (#763): keep UI-reference capture hook isolated from updater setup.
    private let captureContext: MumboReferenceCaptureContext?
    #endif

    init() {
        #if os(macOS) && DEBUG
        let parsedCaptureConfig: MumboUIReferenceCaptureConfig?
        do {
            parsedCaptureConfig = try MumboUIReferenceCaptureParser.parseFromProcessInfo()
        } catch {
            let msg = "[MumboCaptureError] \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(msg.utf8))
            exit(2)
        }
        if let captureConfig = parsedCaptureConfig {
            let context = MumboReferenceCaptureContext(config: captureConfig)
            _store = StateObject(wrappedValue: context.store)
            _preferences = StateObject(wrappedValue: context.preferences)
            _updateService = StateObject(
                wrappedValue: AppUpdateService(
                    preferences: context.preferences,
                    currentVersion: PreferencesView.appShortVersion,
                    openExternalURL: { _ in false },
                    requestTermination: {}
                )
            )
            _rackManager = StateObject(wrappedValue: context.rackManager)
            self.videoViewProvider = context.videoViewProvider
            self.captureContext = context
            MumboReferenceCaptureContext.activeLaunchContext = context
            self.initialCrashGuardSnapshot = MumboStartupCrashGuardSnapshot(
                shouldEnterSafeMode: false,
                uncleanExitCount: 0
            )
            NSApplication.shared.setActivationPolicy(.regular)
            NSWindow.allowsAutomaticWindowTabbing = MumboWindowClosePolicy.allowsAutomaticWindowTabbing
            return
        }
        self.captureContext = nil
        #endif
        MumboCrashBreadcrumbRecorder.shared.installUncaughtExceptionHandler()
        self.initialCrashGuardSnapshot = MumboStartupCrashGuard.shared.recordLaunch()
        let transport = LiveKitVoiceTransport()
        let sessionStore = MumboSessionStore(
            voiceTransport: transport,
            audioSessionCoordinator: transport.audioSessionCoordinator
        )
        let prefs = MumboPreferencesStore()
        _store = StateObject(wrappedValue: sessionStore)
        _preferences = StateObject(wrappedValue: prefs)
        _updateService = StateObject(
            wrappedValue: AppUpdateService(
                preferences: prefs,
                currentVersion: PreferencesView.appShortVersion,
                openExternalURL: { url in
                    #if os(macOS)
                    return NSWorkspace.shared.open(url)
                    #elseif os(iOS)
                    UIApplication.shared.open(url)
                    return true
                    #else
                    return false
                    #endif
                },
                requestTermination: {
                    #if os(macOS)
                    NSApp.terminate(nil)
                    #endif
                }
            )
        )
        _rackManager = StateObject(wrappedValue: AudioPluginRackManager.shared)
        sessionStore.bindRemotePluginObserver(AudioPluginRackManager.shared)
        self.videoViewProvider = LiveKitVideoViewFactory(transport: transport)
        #if os(iOS)
        self.voiceCallController = MumboVoiceCallController(store: sessionStore, transport: transport)
        #endif
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        NSWindow.allowsAutomaticWindowTabbing = MumboWindowClosePolicy.allowsAutomaticWindowTabbing
        #endif
    }

    var body: some Scene {
        WindowGroup("Mumbo") {
            MumboWorkspaceView(
                store: store,
                preferences: preferences,
                rackManager: rackManager,
                videoViewProvider: videoViewProvider
            )
                .environment(\.mumboUpdateService, updateService)
                .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
                .onChange(of: store.isVoiceActive) { _, isActive in
                    updateService.syncVoiceActiveState(isActive)
                }
                .onChange(of: preferences.autoCheckForUpdatesEnabled) { _, enabled in
                    if enabled {
                        startPeriodicUpdateChecksIfNeeded(forceRestart: true)
                    } else {
                        updateService.stopPeriodicChecks()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mumboPresentUpdateSheet)) { _ in
                    showingUpdateSheet = true
                }
                .onReceive(NotificationCenter.default.publisher(for: .mumboCheckForUpdates)) { _ in
                    showingUpdateSheet = true
                    if !updateService.state.isBusy {
                        Task {
                            _ = await updateService.checkForUpdates(
                                manual: true,
                                isVoiceActive: store.isVoiceActive
                            )
                        }
                    }
                }
                .sheet(isPresented: $showingUpdateSheet) {
                    UpdateSheetView(
                        updateService: updateService,
                        isVoiceActive: store.isVoiceActive,
                        onDismiss: { showingUpdateSheet = false }
                    )
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 400)
                .background(
                    MumboMacWindowAccessor { window in
                        appDelegate.attachMainWindow(window)
                    }
                )
                .onAppear {
                    #if os(macOS) && DEBUG
                    if let captureContext {
                        captureContext.activateApplicationForCapture()
                        captureContext.startCaptureIfNeeded()
                        return
                    }
                    #endif
                    appDelegate.bind(
                        store: store,
                        notificationPresenter: notificationPresenter,
                        startupCrashGuard: startupCrashGuard,
                        updateService: updateService
                    )
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    bindNotificationsIfNeeded()
                    bootstrapAudioRackIfNeeded()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    #if os(macOS) && DEBUG
                    if captureContext != nil { return }
                    #endif
                    triggerStaleUpdateCheck()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    #if os(macOS) && DEBUG
                    if captureContext != nil { return }
                    #endif
                    triggerStaleUpdateCheck()
                }
                .onReceive(NotificationCenter.default.publisher(for: .mumboOpenPreferences)) { notification in
                    if let tab = notification.object as? MumboPreferencesTab {
                        settingsTab = tab
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .mumboOpenAudioSettings)) { _ in
                    settingsTab = .audio
                }
                #else
                .onAppear {
                    bindNotificationsIfNeeded()
                    bootstrapAudioRackIfNeeded()
                }
                .onChange(of: store.totalUnreadBadgeCount) { _, count in
                    Task { @MainActor in
                        await notificationPresenter.syncBadgeCount(count)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    triggerStaleUpdateCheck()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    updateService.stopPeriodicChecks()
                    stabilityTimerTask?.cancel()
                    startupCrashGuard.recordCleanTermination()
                    Task { @MainActor in
                        await store.handleApplicationWillTerminate()
                    }
                }
                #endif
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        rackManager.recordLifecycleState(.active)
                        #if os(macOS)
                        appDelegate.refreshApplicationActiveState()
                        #else
                        store.setApplicationActive(true)
                        #endif
                        #if os(macOS) && DEBUG
                        if captureContext == nil {
                            triggerStaleUpdateCheck()
                        }
                        #else
                        triggerStaleUpdateCheck()
                        #endif
                    case .inactive:
                        rackManager.recordLifecycleState(.inactive)
                        store.setApplicationActive(false)
                    case .background:
                        rackManager.recordLifecycleState(.background)
                        store.setApplicationActive(false)
                    @unknown default:
                        break
                    }
                }
                .sheet(
                    isPresented: Binding(
                        get: { pendingRecoveryContext != nil },
                        set: { if !$0 { pendingRecoveryContext = nil } }
                    ),
                    onDismiss: {
                        // Present mandatory update only after the recovery sheet dismissal finishes
                        // to avoid sibling `.sheet` transition races on iOS 17+ / macOS.
                        if presentMandatoryUpdateAfterRecoveryDismiss {
                            presentMandatoryUpdateAfterRecoveryDismiss = false
                            if updateService.isCurrentUpdateMandatory {
                                showingUpdateSheet = true
                            }
                        }
                    }
                ) {
                    if let recovery = pendingRecoveryContext {
                        SafeModeRecoveryView(
                            context: recovery,
                            updateService: updateService,
                            isVoiceActive: store.isVoiceActive,
                            buildDiagnosticsJSON: {
                                MumboDiagnosticsBundleBuilder.makeBundleJSON(
                                    crashBreadcrumbRecorder: crashBreadcrumbRecorder,
                                    startupCrashGuard: startupCrashGuard,
                                    safeModeActive: rackManager.isSafeModeActive,
                                    updateService: updateService,
                                    appVersion: PreferencesView.appShortVersion,
                                    buildNumber: PreferencesView.appBuildNumber
                                )
                            },
                            onStartSafeMode: {
                                startupCrashGuard.markSafeModeEntered()
                                stabilityTimerTask?.cancel()
                                presentMandatoryUpdateAfterRecoveryDismiss = updateService.isCurrentUpdateMandatory
                                pendingRecoveryContext = nil
                                Task { await rackManager.initializeOnStartup(useSafeMode: true) }
                            },
                            onContinueNormally: {
                                startupCrashGuard.acknowledgeAndResetForNormalLaunch()
                                presentMandatoryUpdateAfterRecoveryDismiss = updateService.isCurrentUpdateMandatory
                                pendingRecoveryContext = nil
                                scheduleStartupStabilityTimer()
                                Task { await rackManager.initializeOnStartup(useSafeMode: false) }
                            },
                            onClearCrashBreadcrumb: {
                                crashBreadcrumbRecorder.clear()
                            }
                        )
                        .interactiveDismissDisabled(true)
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1_100, height: 820)
        .commands {
            MumboAppCommands(store: store, appDelegate: appDelegate, updateService: updateService)
        }
        #endif
        #if os(macOS)
        Window("Audio Plugin Mixer", id: MumboWindowID.audioMixer) {
            AudioPluginMixerView(
                rackManager: rackManager,
                store: store,
                showsBackButton: false
            )
            .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
            .frame(minWidth: 760, minHeight: 500)
        }
        .defaultSize(width: 840, height: 580)
        .windowResizability(.contentMinSize)

        Settings {
            PreferencesView(
                store: store,
                preferences: preferences,
                rackManager: rackManager,
                initialTab: settingsTab,
                selectedTab: $settingsTab,
                updateService: updateService
            )
            .preferredColorScheme(preferences.colorSchemeOption.preferredColorScheme)
        }
        #endif
    }

    private func bindNotificationsIfNeeded() {
        guard !didBindNotifications else { return }
        didBindNotifications = true
        #if os(macOS)
        notificationPresenter.bind(to: store) { [appDelegate] in
            appDelegate.reopenMainWindow()
        }
        appDelegate.refreshApplicationActiveState()
        #else
        notificationPresenter.bind(to: store)
        store.setApplicationActive(scenePhase == .active)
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

        let audioRecovery = rackManager.startupRecoveryContext()
        let latestBreadcrumb = crashBreadcrumbRecorder.loadLatestRedacted()
        let combinedRecovery = MumboSafeModeRecoveryContext(
            crashGuard: initialCrashGuardSnapshot,
            audioRack: audioRecovery,
            lastCrashBreadcrumb: latestBreadcrumb
        )
        if combinedRecovery.shouldOfferSafeMode {
            pendingRecoveryContext = combinedRecovery
        } else {
            scheduleStartupStabilityTimer()
            Task { await rackManager.initializeOnStartup(useSafeMode: false) }
        }

        store.startNetworkPathMonitoring()
        startPeriodicUpdateChecksIfNeeded()

        #if DEBUG
        startDebugMCPBridgeIfEnabled()
        #endif
    }

    private func scheduleStartupStabilityTimer() {
        stabilityTimerTask?.cancel()
        let windowSeconds = startupCrashGuard.stabilityWindowSeconds
        stabilityTimerTask = Task { @MainActor in
            let nanos = UInt64(max(1.0, windowSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            startupCrashGuard.markLaunchStabilized()
        }
    }

    private func startPeriodicUpdateChecksIfNeeded(forceRestart: Bool = false) {
        guard forceRestart || !didStartPeriodicUpdateChecks else { return }
        didStartPeriodicUpdateChecks = true
        guard preferences.autoCheckForUpdatesEnabled else { return }

        updateService.startPeriodicChecks(
            initialDelaySeconds: 2.0,
            isVoiceActiveProvider: { store.isVoiceActive },
            onResult: { result in
                handleAutomaticUpdateResult(result)
            }
        )
    }

    private func triggerStaleUpdateCheck() {
        guard preferences.autoCheckForUpdatesEnabled else { return }
        Task { @MainActor in
            if let result = await updateService.checkForUpdatesIfStale(
                isVoiceActive: store.isVoiceActive
            ) {
                handleAutomaticUpdateResult(result)
            }
        }
    }

    private func handleAutomaticUpdateResult(_ result: UpdateCheckResult) {
        // Defer automatic modal presentation while SafeModeRecoveryView is presented to avoid dual-sheet conflict.
        guard pendingRecoveryContext == nil else { return }
        if AppUpdateService.shouldPresentUpdatePrompt(
            for: result,
            isVoiceActive: store.isVoiceActive
        ) {
            showingUpdateSheet = true
        }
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
        controller.bind(to: store, preferences: preferences)
        controller.audioRackAdapter = LiveAudioRackMCPAdapter(rackManager: rackManager)
        let mcpServer = MumboClientMCPServer(session: controller)
        let bridge = MumboClientMCPHTTPBridge(server: mcpServer, port: port)
        debugMCPBridge = bridge
        #if os(macOS)
        appDelegate.registerDebugMCPBridge(bridge)
        #endif
        Task {
            if let bound = try? await bridge.start() {
                let msg = "[Mumbo] DEBUG MCP bridge listening on http://127.0.0.1:\(bound)/mcp\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
        }
    }
    #endif
}

#if os(macOS)
private struct MumboAppCommands: Commands {
    @ObservedObject var store: MumboSessionStore
    let appDelegate: MumboMacAppDelegate
    @ObservedObject var updateService: AppUpdateService
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                appDelegate.reopenMainWindow()
                NotificationCenter.default.post(name: .mumboCheckForUpdates, object: nil)
            }
            .disabled(updateService.state.isBusy)
        }

        CommandGroup(replacing: .newItem) {
            Button("Show Mumbo") {
                appDelegate.reopenMainWindow()
            }
            .keyboardShortcut("0", modifiers: .command)
        }

        CommandMenu("Server") {
            Button("Connection Stats & Server Info…") {
                appDelegate.reopenMainWindow()
                NotificationCenter.default.post(name: .mumboOpenConnectionStats, object: nil)
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(!store.isConnectedToServer)

            Button("Refresh") {
                Task { await store.refreshChannelsAndPresence() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!store.isConnectedToServer)

            Divider()

            Menu("Moderation Console") {
                Button(
                    store.isAdminAuthenticated
                        ? "Operator Session (\(store.adminRole?.displayName ?? "Active"))"
                        : "Operator Sign In…"
                ) {
                    appDelegate.reopenMainWindow()
                    NotificationCenter.default.post(name: .mumboOpenAdminAuth, object: nil)
                }
                .disabled(!store.isConnectedToServer)

                if store.isAdminAuthenticated {
                    Divider()

                    Button("Ban List…") {
                        appDelegate.reopenMainWindow()
                        NotificationCenter.default.post(name: .mumboOpenBanList, object: nil)
                    }
                    .disabled(!store.isConnectedToServer)

                    Button("Registered Users…") {
                        appDelegate.reopenMainWindow()
                        NotificationCenter.default.post(name: .mumboOpenRegisteredUsers, object: nil)
                    }
                    .disabled(!store.isConnectedToServer)
                }
            }
            .disabled(!store.isConnectedToServer)

            Divider()

            Button("Disconnect from Server") {
                Task { await store.disconnectFromServer() }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!store.isConnectedToServer)
        }

        CommandMenu("Channel") {
            Button("Create Channel…") {
                appDelegate.reopenMainWindow()
                NotificationCenter.default.post(name: .mumboCreateChannel, object: nil)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!store.isConnectedToServer)

            Button("Filter Channels…") {
                appDelegate.reopenMainWindow()
                NotificationCenter.default.post(name: .mumboFocusSidebarSearch, object: nil)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!store.isConnectedToServer)

            Button(store.showHiddenChannels ? "Hide Hidden Channels" : "Show Hidden Channels") {
                store.toggleShowHiddenChannels()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(!store.isConnectedToServer)
        }

        CommandMenu("Voice") {
            Button(store.isMuted ? "Unmute" : "Mute") {
                Task { await store.toggleMute() }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(!store.isConnectedToServer || store.isServerMuted || store.isServerDeafened)

            Button(store.isDeafened ? "Undeafen" : "Deafen") {
                Task { await store.toggleDeafen() }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!store.isConnectedToServer || store.isServerDeafened)

            Divider()

            Button("Go Live…") {
                appDelegate.reopenMainWindow()
                NotificationCenter.default.post(name: .mumboOpenGoLive, object: nil)
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(
                !store.isVoiceActive ||
                    !(store.channelMediaACL.allowScreenShare || store.isScreenShareEnabled || store.activeWhipSession != nil)
            )

            Divider()

            Button("Leave Voice Channel") {
                Task { await store.leaveChannel() }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!store.isVoiceActive)
        }

        CommandGroup(after: .windowArrangement) {
            Divider()
            Button("Audio Plugin Mixer…") {
                openWindow(id: MumboWindowID.audioMixer)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
        }
    }
}

@MainActor
private final class MumboMacAppDelegate: NSObject, NSApplicationDelegate {
    private weak var boundStore: MumboSessionStore?
    private weak var notificationPresenter: MumboNotificationPresenter?
    private weak var boundUpdateService: AppUpdateService?
    private var startupCrashGuard: MumboStartupCrashGuard?
    private weak var mainWindow: NSWindow?
    private var mainWindowObserverTokens: [NSObjectProtocol] = []
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private var lastSnapshot: MumboTrayMenuSnapshot?
    private var isTerminating: Bool = false
    private let trayIconRenderer = MumboTrayIconRenderer()
    private var statusMenu: NSMenu?
    private var statusHeaderMenuItem: NSMenuItem?
    private var lastAppliedMenuItems: [MumboTrayMenuItem] = []
    private var isStatusMenuOpen: Bool = false
    private var hasPendingMenuRebuild: Bool = false
    #if DEBUG
    private var debugMCPBridge: MumboClientMCPHTTPBridge?
    #endif

    private lazy var terminationCoordinator = MumboMacTerminationCoordinator(
        runSyncCleanup: { [weak self] in
            MainActor.assumeIsolated {
                self?.performSyncTerminationCleanup()
            }
        },
        runAsyncTeardown: { [weak self] in
            await self?.runSilentStoreTeardown()
        },
        replyToTerminate: {
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        },
        forceExit: {
            _exit(0)
        }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = MumboWindowClosePolicy.allowsAutomaticWindowTabbing
        #if DEBUG
        if let captureContext = MumboReferenceCaptureContext.activeLaunchContext {
            captureContext.handleDidFinishLaunching()
            return
        }
        #endif
        ensureStatusItem()
        refreshStatusItem()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshApplicationActiveState()
    }

    func applicationDidResignActive(_ notification: Notification) {
        refreshApplicationActiveState()
    }

    func refreshApplicationActiveState() {
        guard let store = boundStore else { return }
        let isMainActive: Bool = {
            guard NSApp.isActive,
                  let window = mainWindow ?? NSApp.mainWindow ?? NSApp.keyWindow else {
                return false
            }
            return window.isVisible && !window.isMiniaturized && (window.isMainWindow || window.isKeyWindow)
        }()
        store.setApplicationActive(isMainActive)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MumboWindowClosePolicy.shouldTerminateAfterLastWindowClosed
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let needsTeardown: Bool
        if let store = boundStore {
            needsTeardown = store.isConnectedToServer
                || store.isVoiceActive
                || store.loopbackMode.isActive
                || store.activeWhipSession != nil
        } else {
            needsTeardown = false
        }
        switch terminationCoordinator.handleShouldTerminate(needsTeardown: needsTeardown) {
        case .terminateNow:
            return .terminateNow
        case .terminateLater:
            return .terminateLater
        }
    }

    private func performSyncTerminationCleanup() {
        cleanupUIAndDebugResources()
        boundUpdateService?.stopPeriodicChecks()
        #if DEBUG
        if MumboReferenceCaptureContext.activeLaunchContext == nil {
            startupCrashGuard?.recordCleanTermination()
        }
        #else
        startupCrashGuard?.recordCleanTermination()
        #endif
        boundStore?.stopNetworkPathMonitoring()
        boundStore?.ttsAnnouncer.stop()
        closeAuxiliaryWindows()
        AudioPluginRackManager.shared.recordLifecycleState(.terminating)
    }

    private func runSilentStoreTeardown() async {
        guard let store = boundStore else { return }
        await store.handleApplicationWillTerminate()
    }

    private func cleanupUIAndDebugResources() {
        isTerminating = true
        removeMainWindowObservers()
        cancellables.removeAll()
        trayIconRenderer.stopObserving()
        trayIconRenderer.invalidateCache()
        statusMenu?.delegate = nil
        statusMenu = nil
        statusHeaderMenuItem = nil
        lastAppliedMenuItems.removeAll()
        isStatusMenuOpen = false
        hasPendingMenuRebuild = false
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        #if DEBUG
        stopDebugMCPBridge()
        #endif
    }

    private func closeAuxiliaryWindows() {
        if QLPreviewPanel.sharedPreviewPanelExists() {
            QLPreviewPanel.shared().orderOut(nil)
        }
        for window in NSApp.windows where window !== mainWindow {
            if window.isKind(of: QLPreviewPanel.self) {
                window.orderOut(nil)
                continue
            }
            if isAuxiliaryAppWindow(window), window.isVisible || window.isMiniaturized {
                window.orderOut(nil)
                window.close()
            }
        }
    }

    private func isAuxiliaryAppWindow(_ window: NSWindow) -> Bool {
        let identifier = window.identifier?.rawValue ?? ""
        if identifier.contains(MumboWindowID.audioMixer) || window.title == "Audio Plugin Mixer" {
            return true
        }
        if identifier.contains("com_apple_SwiftUI_Settings_window") || identifier.contains("Settings") {
            return true
        }
        if window.title == "Settings" || window.title.hasSuffix("Settings") || window.title.hasSuffix("Preferences") {
            return window.canBecomeMain
        }
        return false
    }

    private func removeMainWindowObservers() {
        for token in mainWindowObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        mainWindowObserverTokens.removeAll()
    }

    private func handleMainWindowWillClose() {
        #if DEBUG
        if MumboReferenceCaptureContext.activeLaunchContext != nil {
            return
        }
        #endif
        refreshApplicationActiveState()
        guard !isTerminating,
              !terminationCoordinator.isTerminationInProgress,
              MumboWindowClosePolicy.shouldTerminateAfterLastWindowClosed else {
            return
        }
        closeAuxiliaryWindows()
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        !reopenMainWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminationCoordinator.markWillTerminate()
        cleanupUIAndDebugResources()
    }

    #if DEBUG
    func registerDebugMCPBridge(_ bridge: MumboClientMCPHTTPBridge?) {
        debugMCPBridge = bridge
    }

    private func stopDebugMCPBridge() {
        debugMCPBridge?.stop()
        debugMCPBridge = nil
    }
    #endif

    func bind(
        store: MumboSessionStore,
        notificationPresenter: MumboNotificationPresenter? = nil,
        startupCrashGuard: MumboStartupCrashGuard? = nil,
        updateService: AppUpdateService? = nil
    ) {
        if let notificationPresenter {
            self.notificationPresenter = notificationPresenter
        }
        if let startupCrashGuard {
            self.startupCrashGuard = startupCrashGuard
        }
        if let updateService {
            self.boundUpdateService = updateService
        }
        guard boundStore !== store else {
            refreshStatusItem()
            refreshApplicationActiveState()
            return
        }
        boundStore = store
        cancellables.removeAll()
        ensureStatusItem()
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStatusItem()
                self?.syncDockBadge()
            }
            .store(in: &cancellables)
        store.audioTelemetry.$speakingParticipantIDs
            .map { [weak store] speakingIDs -> Bool in
                guard let localID = store?.localTrayParticipantID else { return false }
                return speakingIDs.contains(localID)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] _ in
                guard let store, store.canLocalTraySpeak else { return }
                self?.refreshStatusItem()
            }
            .store(in: &cancellables)
        refreshStatusItem()
        syncDockBadge()
        refreshApplicationActiveState()
    }

    private func syncDockBadge() {
        guard !isTerminating else { return }
        let count = boundStore?.totalUnreadBadgeCount ?? 0
        if let presenter = notificationPresenter {
            Task { @MainActor in
                await presenter.syncBadgeCount(count)
            }
        } else {
            NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        }
    }

    func attachMainWindow(_ window: NSWindow) {
        guard !isTerminating else { return }
        if mainWindow === window && !mainWindowObserverTokens.isEmpty {
            refreshApplicationActiveState()
            return
        }
        removeMainWindowObservers()
        mainWindow = window
        window.tabbingMode = .disallowed
        window.setFrameAutosaveName(MumboWindowClosePolicy.mainWindowFrameAutosaveName)

        let center = NotificationCenter.default
        let willCloseToken = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMainWindowWillClose()
            }
        }
        mainWindowObserverTokens.append(willCloseToken)

        let stateNotificationNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in stateNotificationNames {
            let token = center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshApplicationActiveState()
                }
            }
            mainWindowObserverTokens.append(token)
        }
        refreshApplicationActiveState()
    }

    @discardableResult
    func reopenMainWindow() -> Bool {
        let targetWindow = mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain })
        guard let window = targetWindow else {
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .mumboFocusMainWindow, object: nil)
            return false
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .mumboFocusMainWindow, object: nil)
        return true
    }

    private func ensureStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        statusMenu = menu

        trayIconRenderer.onAccessibilityOptionsChanged = { [weak self] in
            self?.refreshStatusItem(forceIconRedraw: true)
        }
        trayIconRenderer.startObserving()
    }

    private func refreshStatusItem(forceIconRedraw: Bool = false) {
        guard !isTerminating else { return }
        ensureStatusItem()
        guard let statusItem else { return }
        let input = boundStore?.trayInput ?? MumboTrayInput()
        let snapshot = MumboTrayStatusReducer.buildMenu(from: input)

        let previousSnapshot = lastSnapshot
        let iconChanged = forceIconRedraw || previousSnapshot?.iconState != snapshot.iconState
        let statusLineChanged = previousSnapshot?.statusLine != snapshot.statusLine
        let itemsChanged = previousSnapshot == nil || lastAppliedMenuItems != snapshot.items

        lastSnapshot = snapshot

        if let button = statusItem.button, iconChanged || statusLineChanged {
            applyIcon(
                for: snapshot.iconState,
                tooltip: snapshot.statusLine,
                to: button,
                updateImage: iconChanged
            )
        }

        guard let menu = statusMenu else { return }
        if statusLineChanged, let headerItem = statusHeaderMenuItem {
            headerItem.title = snapshot.statusLine
        }
        if itemsChanged {
            if isStatusMenuOpen {
                hasPendingMenuRebuild = true
            } else {
                updateMenuContents(menu, from: snapshot)
            }
        }
    }

    private func applyIcon(
        for state: MumboTrayIconState,
        tooltip: String,
        to button: NSStatusBarButton,
        updateImage: Bool
    ) {
        if updateImage {
            button.image = trayIconRenderer.image(for: state)
        }
        button.alphaValue = CGFloat(state.baseAlpha)
        button.toolTip = tooltip
    }

    private func updateMenuContents(_ menu: NSMenu, from snapshot: MumboTrayMenuSnapshot) {
        menu.removeAllItems()

        let header = NSMenuItem(title: snapshot.statusLine, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        statusHeaderMenuItem = header

        var previousWasConnectedOnly = false
        for (index, item) in snapshot.items.enumerated() {
            if index > 0 {
                if item.isConnectedOnly && !previousWasConnectedOnly {
                    menu.addItem(.separator())
                } else if !item.isConnectedOnly && previousWasConnectedOnly {
                    menu.addItem(.separator())
                } else if item.action == .quit {
                    menu.addItem(.separator())
                }
            }

            let menuItem = NSMenuItem(
                title: item.title,
                action: #selector(handleTrayMenuItem(_:)),
                keyEquivalent: keyEquivalent(for: item.action)
            )
            menuItem.target = self
            menuItem.representedObject = item.action.rawValue
            menuItem.isEnabled = item.isEnabled
            menuItem.state = item.isChecked ? .on : .off
            if item.action == .toggleMute || item.action == .toggleDeafen {
                menuItem.keyEquivalentModifierMask = [.command, .shift]
            } else if item.action == .quit {
                menuItem.keyEquivalentModifierMask = [.command]
            }
            menu.addItem(menuItem)
            previousWasConnectedOnly = item.isConnectedOnly
        }

        lastAppliedMenuItems = snapshot.items
        hasPendingMenuRebuild = false
    }

    private func keyEquivalent(for action: MumboTrayMenuAction) -> String {
        switch action {
        case .toggleMute: return "m"
        case .toggleDeafen: return "d"
        case .quit: return "q"
        default: return ""
        }
    }

    @objc
    private func handleTrayMenuItem(_ sender: NSMenuItem) {
        guard let rawAction = sender.representedObject as? String,
              let action = MumboTrayMenuAction(rawValue: rawAction) else {
            return
        }
        switch action {
        case .openMainWindow:
            reopenMainWindow()
        case .toggleMute:
            Task { @MainActor [weak self] in
                await self?.boundStore?.toggleMute()
            }
        case .toggleDeafen:
            Task { @MainActor [weak self] in
                await self?.boundStore?.toggleDeafen()
            }
        case .leaveChannel:
            Task { @MainActor [weak self] in
                await self?.boundStore?.leaveChannel()
            }
        case .disconnectFromServer:
            Task { @MainActor [weak self] in
                await self?.boundStore?.disconnectFromServer()
            }
        case .openPreferences:
            reopenMainWindow()
            NotificationCenter.default.post(name: .mumboOpenPreferences, object: nil)
        case .quit:
            NSApp.terminate(nil)
        }
    }
}

extension MumboMacAppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu, !isTerminating else { return }
        let input = boundStore?.trayInput ?? MumboTrayInput()
        let snapshot = MumboTrayStatusReducer.buildMenu(from: input)
        lastSnapshot = snapshot
        if let headerItem = statusHeaderMenuItem {
            headerItem.title = snapshot.statusLine
        }
        if !isStatusMenuOpen && (hasPendingMenuRebuild || lastAppliedMenuItems != snapshot.items) {
            updateMenuContents(menu, from: snapshot)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isStatusMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isStatusMenuOpen = false
        guard !isTerminating else { return }
        if hasPendingMenuRebuild {
            let snapshot = lastSnapshot ?? MumboTrayStatusReducer.buildMenu(
                from: boundStore?.trayInput ?? MumboTrayInput()
            )
            updateMenuContents(menu, from: snapshot)
        }
    }
}

private struct MumboMacWindowAccessor: NSViewRepresentable {
    let onWindowResolved: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowObserverNSView {
        let view = WindowObserverNSView()
        view.onWindowResolved = onWindowResolved
        return view
    }

    func updateNSView(_ nsView: WindowObserverNSView, context: Context) {
        nsView.onWindowResolved = onWindowResolved
        if let window = nsView.window {
            onWindowResolved(window)
        }
    }

    final class WindowObserverNSView: NSView {
        var onWindowResolved: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindowResolved?(window)
            }
        }
    }
}
#endif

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
