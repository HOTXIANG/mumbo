#if os(macOS) && DEBUG
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MumboCore
import MumboUI
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

/// Snapshot of AppKit window focus state used by fail-closed pre/post capture assertions.
struct MumboCaptureFocusSnapshot: Equatable, Sendable {
    let appIsActive: Bool
    let windowIsKey: Bool
    let windowNumber: Int
}

/// Decision returned by `MumboCaptureFocusGate` for pre- and post-capture checks.
enum MumboCaptureFocusGateDecision: Equatable, Sendable {
    case pass
    case retryOnce
    case fail(reason: String)
}

/// Pure focus-gate evaluator ensuring `NSApp.isActive && window.isKeyWindow && windowNumber > 0`
/// immediately before and after `screencapture` (at most one bounded re-acquire before capture).
enum MumboCaptureFocusGate {
    static func evaluatePreCapture(
        snapshot: MumboCaptureFocusSnapshot,
        hasRetried: Bool
    ) -> MumboCaptureFocusGateDecision {
        guard snapshot.windowNumber > 0 else {
            return .fail(reason: "Invalid target windowNumber: \(snapshot.windowNumber)")
        }
        if snapshot.appIsActive && snapshot.windowIsKey {
            return .pass
        }
        if !hasRetried {
            return .retryOnce
        }
        return .fail(
            reason: "Target window lost active/key focus immediately before screencapture (appIsActive=\(snapshot.appIsActive), windowIsKey=\(snapshot.windowIsKey))."
        )
    }

    static func evaluatePostCapture(snapshot: MumboCaptureFocusSnapshot) -> MumboCaptureFocusGateDecision {
        guard snapshot.windowNumber > 0 else {
            return .fail(reason: "Invalid target windowNumber after screencapture: \(snapshot.windowNumber)")
        }
        guard snapshot.appIsActive && snapshot.windowIsKey else {
            return .fail(
                reason: "Target window lost active/key focus during screencapture (appIsActive=\(snapshot.appIsActive), windowIsKey=\(snapshot.windowIsKey))."
            )
        }
        return .pass
    }
}

/// Thread-safe snapshot emitted by `MumboCaptureWatchdog` without touching AppKit off the main thread.
struct MumboCaptureWatchdogDiagnostics: Sendable {
    let timeoutSeconds: TimeInterval
    let elapsedSeconds: TimeInterval
    let didStartCapture: Bool
    let appIsActive: Bool
    let windowIsKey: Bool
    let visibleWindows: [String]
    let phase: String

    func toDictionary() -> [String: Any] {
        [
            "timeoutSeconds": timeoutSeconds,
            "elapsedSeconds": (elapsedSeconds * 100).rounded() / 100,
            "didStartCapture": didStartCapture,
            "appIsActive": appIsActive,
            "windowIsKey": windowIsKey,
            "visibleWindows": visibleWindows,
            "phase": phase
        ]
    }
}

/// Background fail-closed watchdog ensuring launch/capture never hangs indefinitely.
final class MumboCaptureWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private let timeoutSeconds: TimeInterval
    private let queue = DispatchQueue(label: "com.mumbo.apple.ui-reference.watchdog", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var startedAt: Date?
    private var isCancelled = false
    private var didFire = false

    private var didStartCapture = false
    private var appIsActive = false
    private var windowIsKey = false
    private var visibleWindows: [String] = []
    private var phase = "initializing"

    init(timeoutSeconds: TimeInterval) {
        self.timeoutSeconds = max(0.05, timeoutSeconds)
    }

    func updateSnapshot(
        didStartCapture: Bool? = nil,
        appIsActive: Bool? = nil,
        windowIsKey: Bool? = nil,
        visibleWindows: [String]? = nil,
        phase: String? = nil
    ) {
        lock.lock()
        if let didStartCapture { self.didStartCapture = didStartCapture }
        if let appIsActive { self.appIsActive = appIsActive }
        if let windowIsKey { self.windowIsKey = windowIsKey }
        if let visibleWindows { self.visibleWindows = visibleWindows }
        if let phase { self.phase = phase }
        lock.unlock()
    }

    func start(onTimeout: @escaping @Sendable (MumboCaptureWatchdogDiagnostics) -> Void) {
        lock.lock()
        guard timer == nil, !isCancelled, !didFire else {
            lock.unlock()
            return
        }
        startedAt = Date()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + timeoutSeconds, leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            guard let diagnostics = self.consumeFireDiagnostics() else { return }
            onTimeout(diagnostics)
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTimer = timer
        timer = nil
        lock.unlock()
        activeTimer?.cancel()
    }

    func consumeFireDiagnostics(now: Date = Date()) -> MumboCaptureWatchdogDiagnostics? {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled, !didFire else { return nil }
        didFire = true
        let activeTimer = timer
        timer = nil
        activeTimer?.cancel()
        let elapsed = startedAt.map { max(0, now.timeIntervalSince($0)) } ?? timeoutSeconds
        return MumboCaptureWatchdogDiagnostics(
            timeoutSeconds: timeoutSeconds,
            elapsedSeconds: elapsed,
            didStartCapture: didStartCapture,
            appIsActive: appIsActive,
            windowIsKey: windowIsKey,
            visibleWindows: visibleWindows,
            phase: phase
        )
    }
}

/// Owns the strictly offline synthetic dependencies and fail-closed WindowServer capture
/// coordinator for `MumboApp` UI-reference capture mode (`MUMBO_UI_REFERENCE_CAPTURE=1`).
@MainActor
final class MumboReferenceCaptureContext {
    static let defaultCaptureTimeoutSeconds: TimeInterval = 30.0
    static let launchFallbackDelaySeconds: TimeInterval = 1.5
    static weak var activeLaunchContext: MumboReferenceCaptureContext?

    let config: MumboUIReferenceCaptureConfig
    let captureTimeoutSeconds: TimeInterval
    let defaultsSuiteName: String
    let userDefaults: UserDefaults
    let preferences: MumboPreferencesStore
    let mockTransport: MockVoiceTransport
    let rackManager: AudioPluginRackManager
    let store: MumboSessionStore
    let videoViewProvider = OfflinePlaceholderVideoViewProvider()

    private var hasStarted = false
    private var didHandleDidFinishLaunching = false
    private var backdropWindow: NSWindow?
    private let watchdog: MumboCaptureWatchdog
    private var launchFallbackWorkItem: DispatchWorkItem?
    private var heartbeatTimer: Timer?
    private var didFinishLaunchingObserver: NSObjectProtocol?

    init(
        config: MumboUIReferenceCaptureConfig,
        captureTimeoutSeconds: TimeInterval = MumboReferenceCaptureContext.defaultCaptureTimeoutSeconds
    ) {
        self.config = config
        self.captureTimeoutSeconds = max(1.0, captureTimeoutSeconds)
        self.watchdog = MumboCaptureWatchdog(timeoutSeconds: self.captureTimeoutSeconds)
        let suiteName = "mumbo.ui-reference.\(UUID().uuidString)"
        self.defaultsSuiteName = suiteName
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            let msg = "[MumboCaptureError] Failed to create ephemeral UserDefaults suite '\(suiteName)'.\n"
            FileHandle.standardError.write(Data(msg.utf8))
            exit(2)
        }
        defaults.removePersistentDomain(forName: suiteName)
        self.userDefaults = defaults

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        prefs.colorSchemeOption = config.scheme == .dark ? .dark : .light
        prefs.autoWatchLiveStreams = false
        self.preferences = prefs

        let transport = MockVoiceTransport()
        transport.inputDevices = [
            MumboAudioDevice(id: "ref-mic-1", name: "Studio Reference Mic", isDefault: true),
            MumboAudioDevice(id: "ref-mic-2", name: "USB Podcast Mic", isDefault: false)
        ]
        transport.outputDevices = [
            MumboAudioDevice(id: "ref-out-1", name: "Desk Monitor Speakers", isDefault: true),
            MumboAudioDevice(id: "ref-out-2", name: "Reference Headphones", isDefault: false)
        ]
        self.mockTransport = transport

        let recoveryStore = MumboSafeModeRecoveryStore(
            userDefaults: defaults,
            pendingKey: "mumbo.ui-reference.recovery.pending",
            lifecycleKey: "mumbo.ui-reference.recovery.lifecycle"
        )
        let rack = AudioPluginRackManager(
            userDefaults: defaults,
            recoveryStore: recoveryStore,
            verificationDelay: .seconds(60)
        )
        self.rackManager = rack

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [SyntheticReferenceURLProtocol.self]
        let stubSession = URLSession(configuration: sessionConfig)

        SyntheticReferenceURLProtocol.activeScenario = config.scenario

        let sessionStore = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: prefs,
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )
        sessionStore.bookmarks = [
            MumboServerBookmark(
                name: "Demo Server",
                baseURLString: MumboUIReferenceFixtures.demoServerURLString,
                identity: "alex",
                displayName: "Alex"
            ),
            MumboServerBookmark(
                name: "Acoustic Lab",
                baseURLString: MumboUIReferenceFixtures.labServerURLString,
                identity: "alex",
                displayName: "Alex"
            )
        ]
        self.store = sessionStore
        sessionStore.bindRemotePluginObserver(rack)
        Self.activeLaunchContext = self
        self.didFinishLaunchingObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidFinishLaunching()
            }
        }
    }

    func activateApplicationForCapture() {
        NSApp.setActivationPolicy(.regular)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
    }

    func handleDidFinishLaunching() {
        guard !didHandleDidFinishLaunching else { return }
        didHandleDidFinishLaunching = true

        activateApplicationForCapture()
        updateWatchdogSnapshot(phase: "did-finish-launching")
        startHeartbeatIfNeeded()
        startWatchdogIfNeeded()

        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLaunchFallbackIfNeeded()
            }
        }
        launchFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchFallbackDelaySeconds, execute: workItem)
    }

    private func handleLaunchFallbackIfNeeded() {
        guard !hasStarted else { return }
        let msg = "[MumboCapture] WindowGroup.onAppear did not fire within \(Self.launchFallbackDelaySeconds)s; activating and triggering fallback.\n"
        FileHandle.standardError.write(Data(msg.utf8))
        activateApplicationForCapture()
        NSApp.unhide(nil)

        if let existingWindow = NSApp.windows.first(where: { isMainWorkspaceWindow($0) })
            ?? NSApp.windows.first(where: { $0.canBecomeMain && $0 !== backdropWindow }) {
            if existingWindow.isMiniaturized {
                existingWindow.deminiaturize(nil)
            }
            existingWindow.makeKeyAndOrderFront(nil)
            if existingWindow.canBecomeMain {
                existingWindow.makeMain()
            }
        } else {
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        }
        updateWatchdogSnapshot(phase: "launch-fallback-triggered")
        startCaptureIfNeeded()
    }

    private func startWatchdogIfNeeded() {
        let outputURL = config.outputURL
        let scenario = config.scenario.rawValue
        let scheme = config.scheme.rawValue
        watchdog.start { diagnostics in
            try? FileManager.default.removeItem(at: outputURL)
            var payload: [String: Any] = [
                "error": "UI-reference capture timed out after \(diagnostics.timeoutSeconds)s (fail-closed watchdog).",
                "scenario": scenario,
                "scheme": scheme
            ]
            for (key, value) in diagnostics.toDictionary() {
                payload[key] = value
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                FileHandle.standardError.write(Data((line + "\n").utf8))
            } else {
                FileHandle.standardError.write(Data("[MumboCaptureError] UI-reference capture timed out.\n".utf8))
            }
            fflush(stderr)
            exit(1)
        }
    }

    private func startHeartbeatIfNeeded() {
        guard heartbeatTimer == nil else { return }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateWatchdogSnapshot()
            }
        }
    }

    private func updateWatchdogSnapshot(windowIsKey: Bool? = nil, phase: String? = nil) {
        let windows = Self.describeWindows()
        let keyFlag = windowIsKey ?? NSApp.keyWindow?.isKeyWindow ?? false
        watchdog.updateSnapshot(
            didStartCapture: hasStarted,
            appIsActive: NSApp.isActive,
            windowIsKey: keyFlag,
            visibleWindows: windows,
            phase: phase
        )
    }

    private static func describeWindows() -> [String] {
        NSApp.windows.map { "\($0.title)#\($0.windowNumber)(visible=\($0.isVisible),key=\($0.isKeyWindow))" }
    }

    private func removeOutputFileIfPresent() {
        try? FileManager.default.removeItem(at: config.outputURL)
    }

    func startCaptureIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        launchFallbackWorkItem?.cancel()
        launchFallbackWorkItem = nil
        startHeartbeatIfNeeded()
        startWatchdogIfNeeded()
        updateWatchdogSnapshot(phase: "capture-started")
        Task { @MainActor in
            await executeCapture()
        }
    }

    private func cleanupAndExit(code: Int32) -> Never {
        launchFallbackWorkItem?.cancel()
        launchFallbackWorkItem = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        watchdog.cancel()
        if let observer = didFinishLaunchingObserver {
            NotificationCenter.default.removeObserver(observer)
            didFinishLaunchingObserver = nil
        }
        backdropWindow?.orderOut(nil)
        backdropWindow = nil
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        NSApp.setActivationPolicy(.regular)
        exit(code)
    }

    private func failClosed(_ message: String, diagnostics: [String: Any] = [:]) -> Never {
        removeOutputFileIfPresent()
        var payload: [String: Any] = [
            "error": message,
            "scenario": config.scenario.rawValue,
            "scheme": config.scheme.rawValue,
            "didStartCapture": hasStarted,
            "appIsActive": NSApp.isActive,
            "visibleWindows": Self.describeWindows()
        ]
        for (key, value) in diagnostics {
            payload[key] = value
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        } else {
            FileHandle.standardError.write(Data("[MumboCaptureError] \(message)\n".utf8))
        }
        fflush(stderr)
        cleanupAndExit(code: 1)
    }

    private func executeCapture() async {
        let appearanceName: NSAppearance.Name = config.scheme == .dark ? .darkAqua : .aqua
        NSApp.appearance = NSAppearance(named: appearanceName)
        NSApp.setActivationPolicy(.regular)

        await seedScenarioState()

        // Allow SwiftUI scene layout and async MainActor tasks to propagate before focusing the target NSWindow.
        await settleAsyncMainActor(duration: 0.25)

        if config.scenario == .quickLook {
            guard let mainWindow = await waitForWindow(matching: isMainWorkspaceWindow(_:)) else {
                failClosed(
                    "Could not locate main MumboApp window before presenting Quick Look.",
                    diagnostics: ["visibleWindows": NSApp.windows.map { "\($0.title)#\($0.windowNumber)" }]
                )
            }
            mainWindow.appearance = NSAppearance(named: appearanceName)
            guard await waitForFocus(window: mainWindow, parentWindow: mainWindow) else {
                failClosed(
                    "Main window failed active/key focus assertion before presenting Quick Look.",
                    diagnostics: [
                        "windowNumber": mainWindow.windowNumber,
                        "appIsActive": NSApp.isActive,
                        "windowIsKey": mainWindow.isKeyWindow
                    ]
                )
            }
            await settleAsyncMainActor(duration: 0.2)
            let pngData = Self.makeSyntheticPreviewPNG(width: 960, height: 600, dark: config.scheme == .dark)
            NotificationCenter.default.post(
                name: .mumboUIReferencePresentQuickLook,
                object: nil,
                userInfo: [
                    "attachmentID": "att-ref-quicklook-1",
                    "pngData": pngData,
                    "width": 960,
                    "height": 600
                ]
            )
            await settleAsyncMainActor(duration: 0.35)
        }

        guard let targetWindow = await resolveTargetWindow() else {
            failClosed(
                "Could not locate target NSWindow for scenario \(config.scenario.rawValue).",
                diagnostics: ["visibleWindows": NSApp.windows.map { "\($0.title)#\($0.windowNumber)" }]
            )
        }

        targetWindow.appearance = NSAppearance(named: appearanceName)
        if config.backdrop != .none {
            let usesTransparentShell = config.scenario == .quickLook
            if !usesTransparentShell {
                targetWindow.isOpaque = true
            }
            installSyntheticBackdrop(behind: targetWindow, appearanceName: appearanceName)
        }

        let focusTarget = await resolveFocusTarget(for: targetWindow)
        let focusAcquired = await waitForFocus(window: focusTarget, parentWindow: targetWindow)
        guard focusAcquired else {
            failClosed(
                "Target window failed active/key focus assertion within \(config.focusTimeoutSeconds)s (zero silent fallback).",
                diagnostics: [
                    "windowNumber": focusTarget.windowNumber,
                    "appIsActive": NSApp.isActive,
                    "windowIsKey": focusTarget.isKeyWindow
                ]
            )
        }

        if config.scenario == .preferencesAudio {
            // Re-post after the Settings window is focused and laid out so ScrollViewReader settles cleanly.
            await settleAsyncMainActor(duration: 0.2)
            NotificationCenter.default.post(name: .mumboUIReferenceScrollPreferencesVoiceProcessing, object: nil)
            await settleAsyncMainActor(duration: 0.25)
        } else if config.scenario == .liveStageActiveStats {
            // Re-assert Stats HUD after LiveStageView finishes mounting its initial layout.
            NotificationCenter.default.post(name: .mumboUIReferenceSetLiveStageStatsHUD, object: true)
            await settleAsyncMainActor(duration: 0.15)
        } else if config.scenario == .audioMixer {
            // Give SwiftUI's AudioPluginMixerView `.task` and `.onAppear` time to bind live meter snapshots
            // and select the synthetic split remote-user track so both badges and FX rack are visible.
            await settleAsyncMainActor(duration: 0.25)
            NotificationCenter.default.post(
                name: .mumboSelectAudioMixerTrack,
                object: MumboTrackKey.remoteUser(identity: "bob")
            )
            await settleAsyncMainActor(duration: 0.2)
        } else if config.scenario == .welcome {
            await settleAsyncMainActor(duration: 0.45)
        } else if config.scenario == .connectedChat
            || config.scenario == .sidebarSearchRevealed
            || config.scenario == .messageActions
            || config.scenario == .messageActionsStates {
            // Allow offline stubbed Photo Stack images to finish decoding before capture.
            await settleAsyncMainActor(duration: 0.5)
        }

        for _ in 0..<max(1, config.settleIterations) {
            await settleAsyncMainActor(duration: 0.05)
            focusTarget.displayIfNeeded()
            targetWindow.displayIfNeeded()
        }

        do {
            try FileManager.default.createDirectory(
                at: config.outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            failClosed("Failed to create output directory: \(error.localizedDescription)")
        }

        // Re-verify active/key focus AFTER all scenario settles and settleIterations.
        // If focus dropped, attempt at most one bounded re-acquire + display flush.
        var hasRetriedFocus = false
        while true {
            let preSnapshot = MumboCaptureFocusSnapshot(
                appIsActive: NSApp.isActive,
                windowIsKey: focusTarget.isKeyWindow,
                windowNumber: focusTarget.windowNumber
            )
            updateWatchdogSnapshot(windowIsKey: preSnapshot.windowIsKey, phase: "pre-capture-focus-check")
            switch MumboCaptureFocusGate.evaluatePreCapture(
                snapshot: preSnapshot,
                hasRetried: hasRetriedFocus
            ) {
            case .pass:
                break
            case .retryOnce:
                hasRetriedFocus = true
                let reacquired = await waitForFocus(window: focusTarget, parentWindow: targetWindow)
                focusTarget.displayIfNeeded()
                targetWindow.displayIfNeeded()
                await settleAsyncMainActor(duration: 0.05)
                focusTarget.displayIfNeeded()
                targetWindow.displayIfNeeded()
                if !reacquired {
                    failClosed(
                        "Target window failed bounded active/key focus re-acquire before screencapture.",
                        diagnostics: [
                            "windowNumber": focusTarget.windowNumber,
                            "appIsActive": NSApp.isActive,
                            "windowIsKey": focusTarget.isKeyWindow
                        ]
                    )
                }
                continue
            case let .fail(reason):
                failClosed(
                    reason,
                    diagnostics: [
                        "windowNumber": preSnapshot.windowNumber,
                        "appIsActive": preSnapshot.appIsActive,
                        "windowIsKey": preSnapshot.windowIsKey
                    ]
                )
            }
            break
        }

        var captureWindowNumber = focusTarget.windowNumber
        var postSnapshot = MumboCaptureFocusSnapshot(
            appIsActive: NSApp.isActive,
            windowIsKey: focusTarget.isKeyWindow,
            windowNumber: captureWindowNumber
        )
        var capturedBytes = 0
        var extraProvenance: [String: Any] = [:]

        if config.scenario == .quickLook {
            let outcome = await captureQuickLookWhenReady(
                focusTarget: focusTarget,
                parentWindow: targetWindow,
                hasRetriedFocus: &hasRetriedFocus
            )
            switch outcome {
            case let .ready(attempts, elapsedSeconds, evaluation, frameWidth, frameHeight, bytes):
                captureWindowNumber = focusTarget.windowNumber
                postSnapshot = MumboCaptureFocusSnapshot(
                    appIsActive: NSApp.isActive,
                    windowIsKey: focusTarget.isKeyWindow,
                    windowNumber: captureWindowNumber
                )
                if case let .fail(reason) = MumboCaptureFocusGate.evaluatePostCapture(snapshot: postSnapshot) {
                    removeOutputFileIfPresent()
                    failClosed(
                        reason,
                        diagnostics: [
                            "windowNumber": postSnapshot.windowNumber,
                            "appIsActive": postSnapshot.appIsActive,
                            "windowIsKey": postSnapshot.windowIsKey
                        ]
                    )
                }
                capturedBytes = bytes
                extraProvenance["readinessAttempts"] = attempts
                extraProvenance["readinessElapsedSeconds"] = (elapsedSeconds * 100).rounded() / 100
                extraProvenance["readinessFrameSize"] = "\(frameWidth)x\(frameHeight)"
                extraProvenance["readinessMetrics"] = evaluation.metrics.toDictionary()
            case let .timedOut(attempts, elapsedSeconds, lastEvaluation, frameWidth, frameHeight, bytes):
                removeOutputFileIfPresent()
                let reason = lastEvaluation.reason?.rawValue ?? "unknown"
                failClosed(
                    "QLPreviewPanel failed content-readiness gate within \(MumboQuickLookReadinessConfig.defaultMaxWaitSeconds)s (lastReason=\(reason), attempts=\(attempts)).",
                    diagnostics: [
                        "windowNumber": focusTarget.windowNumber,
                        "appIsActive": NSApp.isActive,
                        "windowIsKey": focusTarget.isKeyWindow,
                        "bytes": bytes,
                        "readinessAttempts": attempts,
                        "readinessTimeoutSeconds": MumboQuickLookReadinessConfig.defaultMaxWaitSeconds,
                        "readinessElapsedSeconds": (elapsedSeconds * 100).rounded() / 100,
                        "readinessFrameSize": "\(frameWidth)x\(frameHeight)",
                        "lastReadinessReason": reason,
                        "lastReadinessMetrics": lastEvaluation.metrics.toDictionary()
                    ]
                )
            }
        } else {
            let finalPreSnapshot = MumboCaptureFocusSnapshot(
                appIsActive: NSApp.isActive,
                windowIsKey: focusTarget.isKeyWindow,
                windowNumber: captureWindowNumber
            )
            guard finalPreSnapshot.appIsActive && finalPreSnapshot.windowIsKey && finalPreSnapshot.windowNumber > 0 else {
                failClosed(
                    "Target window failed final active/key focus assertion immediately before screencapture.",
                    diagnostics: [
                        "windowNumber": finalPreSnapshot.windowNumber,
                        "appIsActive": finalPreSnapshot.appIsActive,
                        "windowIsKey": finalPreSnapshot.windowIsKey
                    ]
                )
            }

            updateWatchdogSnapshot(windowIsKey: true, phase: "running-screencapture")
            let result = runScreencapture(windowNumber: captureWindowNumber, to: config.outputURL)

            // Immediately verify focus remained active/key throughout screencapture.
            postSnapshot = MumboCaptureFocusSnapshot(
                appIsActive: NSApp.isActive,
                windowIsKey: focusTarget.isKeyWindow,
                windowNumber: captureWindowNumber
            )
            updateWatchdogSnapshot(windowIsKey: postSnapshot.windowIsKey, phase: "post-capture-focus-check")
            if case let .fail(reason) = MumboCaptureFocusGate.evaluatePostCapture(snapshot: postSnapshot) {
                removeOutputFileIfPresent()
                failClosed(
                    reason,
                    diagnostics: [
                        "windowNumber": postSnapshot.windowNumber,
                        "appIsActive": postSnapshot.appIsActive,
                        "windowIsKey": postSnapshot.windowIsKey
                    ]
                )
            }

            guard result.exitCode == 0 else {
                failClosed(
                    "screencapture exited with status \(result.exitCode).",
                    diagnostics: ["stderr": result.stderr, "windowNumber": captureWindowNumber]
                )
            }

            guard let pngData = try? Data(contentsOf: config.outputURL) else {
                failClosed("Captured PNG file missing or unreadable at \(config.outputURL.path).")
            }
            guard Self.hasPNGSignature(pngData) else {
                failClosed("Captured file does not start with a valid PNG signature.", diagnostics: ["bytes": pngData.count])
            }
            guard pngData.count >= config.minimumPNGBytes else {
                failClosed(
                    "Captured PNG is too small (\(pngData.count) < \(config.minimumPNGBytes) bytes).",
                    diagnostics: ["bytes": pngData.count]
                )
            }
            capturedBytes = pngData.count
        }

        var provenance: [String: Any] = [
            "scenario": config.scenario.rawValue,
            "scheme": config.scheme.rawValue,
            "scene": config.scenario.sceneName,
            "backdrop": config.backdrop.rawValue,
            "windowNumber": postSnapshot.windowNumber,
            "appIsActive": postSnapshot.appIsActive,
            "windowIsKey": postSnapshot.windowIsKey,
            "bytes": capturedBytes,
            "macOSVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "method": "screencapture -x -o -l"
        ]
        for (key, value) in extraProvenance {
            provenance[key] = value
        }
        if let json = try? JSONSerialization.data(withJSONObject: provenance, options: [.sortedKeys]),
           let line = String(data: json, encoding: .utf8) {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
            fflush(stdout)
        }

        cleanupAndExit(code: 0)
    }

    private func seedScenarioState() async {
        let demoBookmark = MumboServerBookmark(
            name: "Demo Server",
            baseURLString: MumboUIReferenceFixtures.demoServerURLString,
            identity: "alex",
            displayName: "Alex"
        )

        switch config.scenario {
        case .welcome:
            return

        case .connectedChat:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")

        case .sidebarSearchRevealed:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            await settleAsyncMainActor(duration: 0.2)
            NotificationCenter.default.post(name: .mumboFocusSidebarSearch, object: nil)

        case .quickLook:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            // Quick Look presentation is deferred until after `mainWindow` is active and key in `executeCapture()`.

        case .messageActions:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            await settleAsyncMainActor(duration: 0.25)
            NotificationCenter.default.post(name: .mumboUIReferenceSetMessageComposerMode, object: "reply")

        case .messageActionsStates:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            await settleAsyncMainActor(duration: 0.25)
            NotificationCenter.default.post(name: .mumboUIReferenceSetMessageComposerMode, object: "edit")

        case .liveStage:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            let (screenTrack, whipTrack) = makeSyntheticLiveTracks(screenSubscribed: true, whipSubscribed: false)
            mockTransport.simulateRemoteVideoTrack(screenTrack)
            mockTransport.simulateRemoteVideoTrack(whipTrack)
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            _ = await store.watchLiveTrack(trackID: "TR_screen")
            store.focusStageTrack(trackID: "TR_screen")
            store.stageLayoutMode = .inline
            store.toast = nil

        case .liveStageOndemand:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            let (screenTrack, whipTrack) = makeSyntheticLiveTracks(screenSubscribed: false, whipSubscribed: false)
            mockTransport.simulateRemoteVideoTrack(screenTrack)
            mockTransport.simulateRemoteVideoTrack(whipTrack)
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            store.stageLayoutMode = .inline
            store.toast = nil

        case .liveStageActiveStats:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            let (screenTrack, whipTrack) = makeSyntheticLiveTracks(screenSubscribed: true, whipSubscribed: true)
            mockTransport.mockVideoQoSSnapshots = [
                "TR_screen": VideoQoSSnapshot(
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    bitrateKbps: 4_850,
                    packetLossRatio: 0.002,
                    jitterMs: 3.4,
                    rttMs: 18,
                    codec: "AV1",
                    simulcastLayer: "high",
                    updatedAt: "2026-12-27T05:02:00Z"
                ),
                "TR_whip": VideoQoSSnapshot(
                    width: 1280,
                    height: 720,
                    fps: 30,
                    bitrateKbps: 2_600,
                    packetLossRatio: 0.004,
                    jitterMs: 4.8,
                    rttMs: 22,
                    codec: "H264",
                    simulcastLayer: "mid",
                    updatedAt: "2026-12-27T05:02:00Z"
                )
            ]
            mockTransport.simulateRemoteVideoTrack(screenTrack)
            mockTransport.simulateRemoteVideoTrack(whipTrack)
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            _ = await store.watchLiveTrack(trackID: "TR_screen")
            _ = await store.watchLiveTrack(trackID: "TR_whip")
            store.focusStageTrack(trackID: "TR_screen")
            store.stageLayoutMode = .inline
            store.toast = nil
            await settleAsyncMainActor(duration: 0.2)
            NotificationCenter.default.post(name: .mumboUIReferenceSetLiveStageStatsHUD, object: true)

        case .goLiveDirect:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            store.toast = nil
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "quickShare")
            store.isGoLiveSheetPresented = true

        case .goLiveWhip:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            _ = await store.startWhipIngress(title: "Alex Synth Live", preset: .bypass)
            store.toast = nil
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "whipStream")
            store.isGoLiveSheetPresented = true

        case .goLiveWhipE2EE:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "lobby-e2ee")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: false))
            await store.refreshChannelLiveStreams(channelID: "lobby-e2ee")
            store.toast = nil
            NotificationCenter.default.post(name: .mumboUIReferenceSelectChannel, object: "lobby-e2ee")
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "whipStream")
            store.isGoLiveSheetPresented = true

        case .preferencesAudio:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.participants = [
                MumboParticipant(id: "alex", displayName: "Alex", channelID: "studio-a", isSelf: true),
                MumboParticipant(id: "maya", displayName: "Maya", channelID: "studio-a", talkingState: .talking, audioLevel: 0.65),
                MumboParticipant(id: "bob", displayName: "Bob", channelID: "studio-a", talkingState: .passive, audioLevel: 0.0)
            ]
            store.audioTelemetry.updateParticipants(mockTransport.participants)
            mockTransport.simulateDownlinkAudioMixEvent(.mixTrackSubscribed(trackName: "mumbo-mix:alex"))
            await settleAsyncMainActor(duration: 0.2)
            NotificationCenter.default.post(name: .mumboOpenAudioSettings, object: nil)

        case .audioMixer:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.participants = [
                MumboParticipant(id: "alex", displayName: "Alex", channelID: "studio-a", isSelf: true),
                MumboParticipant(id: "maya", displayName: "Maya", channelID: "studio-a", talkingState: .talking, audioLevel: 0.65),
                MumboParticipant(id: "bob", displayName: "Bob", channelID: "studio-a", talkingState: .passive, audioLevel: 0.0)
            ]
            store.audioTelemetry.updateParticipants(mockTransport.participants)
            mockTransport.simulateDownlinkAudioMixEvent(.mixTrackSubscribed(trackName: "mumbo-mix:alex"))
            seedSyntheticAudioRack()
            await settleAsyncMainActor(duration: 0.25)
            store.toast = nil
            NotificationCenter.default.post(name: .mumboOpenAudioMixer, object: nil)
            await settleAsyncMainActor(duration: 0.2)
            NotificationCenter.default.post(
                name: .mumboSelectAudioMixerTrack,
                object: MumboTrackKey.remoteUser(identity: "bob")
            )

        case .sidebarCategories:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "lobby")
            mockTransport.participants = [
                MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", talkingState: .talking, audioLevel: 0.65),
                MumboParticipant(id: "leo", displayName: "Leo", channelID: "lobby", isMuted: true, talkingState: .passive, audioLevel: 0.0)
            ]
            store.audioTelemetry.updateParticipants(mockTransport.participants)
        }
    }

    private func makeSyntheticLiveTracks(
        screenSubscribed: Bool,
        whipSubscribed: Bool
    ) -> (RemoteVideoTrackInfo, RemoteVideoTrackInfo) {
        let screenTrack = RemoteVideoTrackInfo(
            id: "TR_screen",
            participantID: "bob",
            source: .screenShare,
            isSubscribed: screenSubscribed,
            streamKind: .screenShare,
            width: 1920,
            height: 1080,
            fps: 60,
            hasAudioTrack: true
        )
        let whipTrack = RemoteVideoTrackInfo(
            id: "TR_whip",
            participantID: "whip-obs",
            source: .screenShare,
            isSubscribed: whipSubscribed,
            streamKind: .whipIngress,
            width: 1280,
            height: 720,
            fps: 30,
            hasAudioTrack: true
        )
        return (screenTrack, whipTrack)
    }

    private func connectAndJoinStudio(bookmark: MumboServerBookmark, targetChannelID: String) async {
        await store.connect(to: bookmark, autoJoinRoot: false)
        let resolvedChannel: MumboChannel?
        if let target = store.channels.first(where: { $0.id == targetChannelID }) {
            resolvedChannel = target
        } else {
            resolvedChannel = store.channels.first
        }
        if let target = resolvedChannel {
            await store.joinChannel(target, isUserInitiated: true)
            NotificationCenter.default.post(name: .mumboUIReferenceSelectChannel, object: target.id)
            // Deterministic barrier: await channel chat history and sidebar inbox/presence hydration
            // so chat scenarios never capture "No messages in #Studio A yet.".
            await store.refreshChannelsAndPresence()
            _ = await store.refreshDirectConversations()
            _ = await store.loadChannelHistory(channelID: target.id)
            if store.chatMessages(for: target.id).isEmpty {
                await settleAsyncMainActor(duration: 0.15)
                _ = await store.loadChannelHistory(channelID: target.id)
            }
            if store.chatMessages(for: target.id).isEmpty {
                failClosed(
                    "Chat history remained empty after deterministic load barrier for channel '\(target.id)'."
                )
            }
            await settleAsyncMainActor(duration: 0.15)
        }
        mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
        // Clear transient join toast so LiveStage header pills and chat banners stay unobstructed.
        store.toast = nil
    }

    private func seedSyntheticAudioRack() {
        rackManager.pluginChainByTrack = [
            MumboTrackKey.input.rawKey: [
                MumboTrackPlugin(
                    id: "syn-eq-1",
                    name: "Reference Voice EQ",
                    subtitle: "Synthetic AU Fixture",
                    source: .audioUnit,
                    identifier: "org.example.au.voiceeq",
                    bypassed: false,
                    stageGain: 1.0,
                    mix: 0.85,
                    autoLoad: true
                ),
                MumboTrackPlugin(
                    id: "syn-comp-1",
                    name: "Warm Optical Compressor",
                    subtitle: "Synthetic AU Fixture",
                    source: .audioUnit,
                    identifier: "org.example.au.optocomp",
                    bypassed: false,
                    stageGain: 1.15,
                    mix: 0.72,
                    autoLoad: true
                )
            ],
            MumboTrackKey.masterBus1.rawKey: [
                MumboTrackPlugin(
                    id: "syn-lim-1",
                    name: "Broadcast Peak Limiter",
                    subtitle: "Synthetic AU Fixture",
                    source: .audioUnit,
                    identifier: "org.example.au.limiter",
                    bypassed: false,
                    stageGain: 1.0,
                    mix: 1.0,
                    autoLoad: true
                )
            ],
            MumboTrackKey.remoteUser(identity: "bob").rawKey: [
                MumboTrackPlugin(
                    id: "syn-deess-bob-1",
                    name: "Reference Vocal De-Esser",
                    subtitle: "Synthetic AU Fixture",
                    source: .audioUnit,
                    identifier: "org.example.au.deesser",
                    bypassed: false,
                    stageGain: 1.0,
                    mix: 0.78,
                    autoLoad: true
                )
            ]
        ]
        mockTransport.rackMeterSnapshot = MumboAudioRackMeterSnapshot(
            inputRMS: 0.42,
            inputPeak: 0.68,
            outputRMS: 0.51,
            outputPeak: 0.79,
            activeInputPlugins: 2,
            activeMasterPlugins: 1,
            sampleRateHz: 48_000,
            bufferFrames: 480,
            sidetoneRMS: 0.14,
            sidetonePeak: 0.25,
            activeSidetonePlugins: 0,
            masterBus2RMS: 0.0,
            masterBus2Peak: 0.0,
            activeMasterBus2Plugins: 0,
            sidetoneEnabled: true,
            masterBus1Enabled: true,
            masterBus2Enabled: false
        )
    }

    private func resolveTargetWindow() async -> NSWindow? {
        await waitForWindow(matching: isTargetCandidateWindow(_:))
    }

    private func waitForWindow(matching predicate: (NSWindow) -> Bool) async -> NSWindow? {
        let deadline = Date().addingTimeInterval(max(1.5, config.focusTimeoutSeconds))
        while Date() < deadline {
            if let window = findWindow(matching: predicate) {
                return window
            }
            await settleAsyncMainActor(duration: 0.08)
        }
        return findWindow(matching: predicate)
    }

    private func findWindow(matching predicate: (NSWindow) -> Bool) -> NSWindow? {
        if config.scenario == .quickLook,
           QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(),
           panel.isVisible,
           panel.windowNumber > 0,
           predicate(panel) {
            return panel
        }
        return NSApp.windows.first(where: predicate)
    }

    private func isMainWorkspaceWindow(_ win: NSWindow) -> Bool {
        guard win.isVisible, win.canBecomeMain, win.windowNumber > 0, win !== backdropWindow else {
            return false
        }
        let title = win.title.lowercased()
        let idRaw = win.identifier?.rawValue.lowercased() ?? ""
        return !idRaw.contains(MumboWindowID.audioMixer)
            && !idRaw.contains("settings")
            && !idRaw.contains("preferences")
            && title != "audio plugin mixer"
    }

    private func isTargetCandidateWindow(_ win: NSWindow) -> Bool {
        switch config.scenario {
        case .quickLook:
            guard QLPreviewPanel.sharedPreviewPanelExists(),
                  let panel = QLPreviewPanel.shared() else {
                return false
            }
            return win === panel && panel.isVisible && panel.windowNumber > 0

        case .audioMixer:
            guard win.isVisible, win.windowNumber > 0, win !== backdropWindow else { return false }
            let idRaw = win.identifier?.rawValue.lowercased() ?? ""
            return idRaw.contains(MumboWindowID.audioMixer) || win.title == "Audio Plugin Mixer"

        case .preferencesAudio:
            guard win.isVisible, win.windowNumber > 0, win !== backdropWindow else { return false }
            let idRaw = win.identifier?.rawValue.lowercased() ?? ""
            let title = win.title.lowercased()
            return idRaw.contains("settings")
                || idRaw.contains("preferences")
                || title.contains("settings")
                || title.contains("preferences")
                || title == "audio"

        default:
            return isMainWorkspaceWindow(win)
        }
    }

    private func resolveFocusTarget(for targetWindow: NSWindow) async -> NSWindow {
        switch config.scenario {
        case .goLiveDirect, .goLiveWhip, .goLiveWhipE2EE:
            let deadline = Date().addingTimeInterval(1.5)
            while targetWindow.attachedSheet == nil && Date() < deadline {
                await settleAsyncMainActor(duration: 0.05)
            }
            return targetWindow.attachedSheet ?? targetWindow
        default:
            return targetWindow
        }
    }

    private func waitForFocus(window: NSWindow, parentWindow: NSWindow) async -> Bool {
        activateApplicationForCapture()
        if parentWindow !== window {
            parentWindow.makeKeyAndOrderFront(nil)
        }
        window.makeKeyAndOrderFront(nil)
        if window.canBecomeMain {
            window.makeMain()
        }

        let deadline = Date().addingTimeInterval(max(0.2, config.focusTimeoutSeconds))
        while Date() < deadline {
            if NSApp.isActive && window.isKeyWindow {
                return true
            }
            activateApplicationForCapture()
            window.makeKeyAndOrderFront(nil)
            await settleAsyncMainActor(duration: 0.06)
        }
        return NSApp.isActive && window.isKeyWindow
    }

    private func installSyntheticBackdrop(behind window: NSWindow, appearanceName: NSAppearance.Name) {
        let pad: CGFloat = 64
        let frame = window.frame.insetBy(dx: -pad, dy: -pad)
        let backdrop = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backdrop.isReleasedWhenClosed = false
        backdrop.ignoresMouseEvents = true
        backdrop.hasShadow = false
        backdrop.appearance = NSAppearance(named: appearanceName)
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        if config.backdrop == .gradient {
            let gradient = CAGradientLayer()
            gradient.frame = view.bounds
            gradient.startPoint = CGPoint(x: 0.0, y: 1.0)
            gradient.endPoint = CGPoint(x: 1.0, y: 0.0)
            if config.scheme == .dark {
                gradient.colors = [
                    NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.20, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.16, green: 0.10, blue: 0.24, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.08, green: 0.19, blue: 0.22, alpha: 1.0).cgColor
                ]
            } else {
                gradient.colors = [
                    NSColor(calibratedRed: 0.82, green: 0.90, blue: 0.99, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.92, green: 0.86, blue: 0.98, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.84, green: 0.96, blue: 0.92, alpha: 1.0).cgColor
                ]
            }
            view.layer?.addSublayer(gradient)
        } else {
            view.layer?.backgroundColor = (
                config.scheme == .dark
                    ? NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.17, alpha: 1.0)
                    : NSColor(calibratedRed: 0.87, green: 0.90, blue: 0.95, alpha: 1.0)
            ).cgColor
        }
        backdrop.contentView = view
        backdrop.order(.below, relativeTo: window.windowNumber)
        backdropWindow = backdrop
    }

    /// Yields the MainActor periodically so Swift Concurrency tasks (Quick Look fetch, Welcome
    /// server probes, Photo Stack image decoding) execute while AppKit processes window events.
    private func settleAsyncMainActor(duration: TimeInterval) async {
        let deadline = Date().addingTimeInterval(max(0, duration))
        repeat {
            pumpEvents(duration: 0.015)
            try? await Task.sleep(for: .milliseconds(25))
        } while Date() < deadline
    }

    private func pumpEvents(duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(max(0, duration))
        while true {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
            if deadline.timeIntervalSinceNow <= 0 {
                break
            }
            if let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            } else {
                break
            }
        }
    }

    private func captureQuickLookWhenReady(
        focusTarget: NSWindow,
        parentWindow: NSWindow,
        hasRetriedFocus: inout Bool
    ) async -> MumboQuickLookPollOutcome {
        var attemptNumber = 0
        var localHasRetriedFocus = hasRetriedFocus
        let outcome = await MumboQuickLookReadinessPoller.waitUntilReady(
            maxWaitSeconds: MumboQuickLookReadinessConfig.defaultMaxWaitSeconds,
            pollIntervalSeconds: MumboQuickLookReadinessConfig.defaultPollIntervalSeconds,
            requireConfirmation: true,
            sleep: { interval in
                await self.settleAsyncMainActor(duration: interval)
                focusTarget.displayIfNeeded()
                parentWindow.displayIfNeeded()
            },
            attempt: {
                attemptNumber += 1

                while true {
                    let preSnapshot = MumboCaptureFocusSnapshot(
                        appIsActive: NSApp.isActive,
                        windowIsKey: focusTarget.isKeyWindow,
                        windowNumber: focusTarget.windowNumber
                    )
                    self.updateWatchdogSnapshot(
                        windowIsKey: preSnapshot.windowIsKey,
                        phase: "quicklook-pre-poll-focus-check"
                    )
                    switch MumboCaptureFocusGate.evaluatePreCapture(
                        snapshot: preSnapshot,
                        hasRetried: localHasRetriedFocus
                    ) {
                    case .pass:
                        break
                    case .retryOnce:
                        localHasRetriedFocus = true
                        let reacquired = await self.waitForFocus(window: focusTarget, parentWindow: parentWindow)
                        focusTarget.displayIfNeeded()
                        parentWindow.displayIfNeeded()
                        if !reacquired {
                            self.failClosed(
                                "QLPreviewPanel lost active/key focus during readiness polling.",
                                diagnostics: [
                                    "windowNumber": focusTarget.windowNumber,
                                    "appIsActive": NSApp.isActive,
                                    "windowIsKey": focusTarget.isKeyWindow,
                                    "readinessAttempts": attemptNumber
                                ]
                            )
                        }
                        continue
                    case let .fail(reason):
                        self.failClosed(
                            reason,
                            diagnostics: [
                                "windowNumber": preSnapshot.windowNumber,
                                "appIsActive": preSnapshot.appIsActive,
                                "windowIsKey": preSnapshot.windowIsKey,
                                "readinessAttempts": attemptNumber
                            ]
                        )
                    }
                    break
                }

                let windowNumber = focusTarget.windowNumber
                self.updateWatchdogSnapshot(
                    windowIsKey: true,
                    phase: "quicklook-running-screencapture-\(attemptNumber)"
                )
                let result = self.runScreencapture(windowNumber: windowNumber, to: self.config.outputURL)

                let postSnapshot = MumboCaptureFocusSnapshot(
                    appIsActive: NSApp.isActive,
                    windowIsKey: focusTarget.isKeyWindow,
                    windowNumber: windowNumber
                )
                self.updateWatchdogSnapshot(
                    windowIsKey: postSnapshot.windowIsKey,
                    phase: "quicklook-post-poll-focus-check"
                )
                if case let .fail(reason) = MumboCaptureFocusGate.evaluatePostCapture(snapshot: postSnapshot) {
                    self.removeOutputFileIfPresent()
                    self.failClosed(
                        reason,
                        diagnostics: [
                            "windowNumber": postSnapshot.windowNumber,
                            "appIsActive": postSnapshot.appIsActive,
                            "windowIsKey": postSnapshot.windowIsKey,
                            "readinessAttempts": attemptNumber
                        ]
                    )
                }

                guard result.exitCode == 0 else {
                    self.failClosed(
                        "screencapture exited with status \(result.exitCode).",
                        diagnostics: [
                            "stderr": result.stderr,
                            "windowNumber": windowNumber,
                            "readinessAttempts": attemptNumber
                        ]
                    )
                }

                guard let pngData = try? Data(contentsOf: self.config.outputURL) else {
                    self.failClosed("Captured PNG file missing or unreadable at \(self.config.outputURL.path).")
                }
                guard Self.hasPNGSignature(pngData) else {
                    self.failClosed(
                        "Captured file does not start with a valid PNG signature.",
                        diagnostics: ["bytes": pngData.count, "readinessAttempts": attemptNumber]
                    )
                }
                guard pngData.count >= self.config.minimumPNGBytes else {
                    self.failClosed(
                        "Captured PNG is too small (\(pngData.count) < \(self.config.minimumPNGBytes) bytes).",
                        diagnostics: ["bytes": pngData.count, "readinessAttempts": attemptNumber]
                    )
                }

                let evaluation = Self.evaluateQuickLookPNGReadiness(from: pngData)
                return MumboQuickLookPollAttempt(
                    evaluation: evaluation,
                    frameWidth: evaluation.metrics.width,
                    frameHeight: evaluation.metrics.height,
                    bytes: pngData.count
                )
            }
        )
        hasRetriedFocus = localHasRetriedFocus
        return outcome
    }

    private static func evaluateQuickLookPNGReadiness(from pngData: Data) -> MumboQuickLookReadinessResult {
        autoreleasepool {
            let emptyMetrics = MumboQuickLookReadinessMetrics(
                width: 0,
                height: 0,
                sampleCount: 0,
                nonCenterSampleCount: 0,
                uniqueQuantizedColors: 0,
                modeFraction: 1.0,
                maxChannelSpread: 0,
                flatAchromaticCornerCount: 0,
                maxCornerChannelDiff: 0,
                flatAchromaticEdgeStripCount: 0
            )
            guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return .notReady(reason: .invalidImageBuffer, metrics: emptyMetrics)
            }
            let width = cgImage.width
            let height = cgImage.height
            let bytesPerRow = width * 4
            guard width > 0, height > 0 else {
                return .notReady(reason: .invalidImageBuffer, metrics: emptyMetrics)
            }
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            var rgbaBytes = [UInt8](repeating: 0, count: height * bytesPerRow)
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let drew: Bool = rgbaBytes.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      let context = CGContext(
                          data: baseAddress,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drew else {
                return .notReady(reason: .invalidImageBuffer, metrics: emptyMetrics)
            }
            return MumboQuickLookCaptureReadiness.evaluate(
                rgbaBytes: rgbaBytes,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow
            )
        }
    }

    private func runScreencapture(windowNumber: Int, to url: URL) -> (exitCode: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(windowNumber), url.path]

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: stderrData, encoding: .utf8) ?? "")
    }

    private static func hasPNGSignature(_ data: Data) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= signature.count else { return false }
        return Array(data.prefix(signature.count)) == signature
    }

    /// Generates an offline procedural PNG test fixture for Quick Look and Photo Stack (NOT a UI screenshot).
    nonisolated static func makeSyntheticPreviewPNG(width: Int, height: Int, dark: Bool, variant: Int = 0) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Data()
        }
        let colors: [CGColor]
        switch (variant % 3, dark) {
        case (1, false):
            colors = [
                CGColor(red: 0.99, green: 0.85, blue: 0.72, alpha: 1.0),
                CGColor(red: 0.91, green: 0.45, blue: 0.56, alpha: 1.0)
            ]
        case (1, true):
            colors = [
                CGColor(red: 0.30, green: 0.14, blue: 0.22, alpha: 1.0),
                CGColor(red: 0.72, green: 0.28, blue: 0.40, alpha: 1.0)
            ]
        case (2, false):
            colors = [
                CGColor(red: 0.75, green: 0.94, blue: 0.84, alpha: 1.0),
                CGColor(red: 0.24, green: 0.66, blue: 0.58, alpha: 1.0)
            ]
        case (2, true):
            colors = [
                CGColor(red: 0.08, green: 0.22, blue: 0.20, alpha: 1.0),
                CGColor(red: 0.16, green: 0.52, blue: 0.46, alpha: 1.0)
            ]
        case (_, true):
            colors = [
                CGColor(red: 0.08, green: 0.12, blue: 0.24, alpha: 1.0),
                CGColor(red: 0.18, green: 0.42, blue: 0.72, alpha: 1.0)
            ]
        default:
            colors = [
                CGColor(red: 0.80, green: 0.90, blue: 0.99, alpha: 1.0),
                CGColor(red: 0.35, green: 0.58, blue: 0.92, alpha: 1.0)
            ]
        }
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: width, y: height),
                options: []
            )
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
        let offsetX = (variant % 3) * (width / 12)
        ctx.fillEllipse(in: CGRect(x: width / 8 + offsetX, y: height / 4, width: width / 2, height: height / 2))

        guard let cgImage = ctx.makeImage() else { return Data() }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return Data()
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return mutableData as Data
    }
}

/// Offline `URLProtocol` serving strictly synthetic RFC 2606 / `.demo.local` API fixtures.
private final class SyntheticReferenceURLProtocol: URLProtocol {
    static var activeScenario: MumboUIReferenceScenario = .connectedChat

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let path = url.path
        let method = request.httpMethod ?? "GET"

        let statusCode: Int
        let body: String
        var contentType = "application/json"
        var rawData: Data?

        if path.hasSuffix("/api/v1/status") {
            statusCode = 200
            let isLab = url.host?.contains("lab.") == true
            body = """
            {"status":"ok","version":"1.0.0","channel_count":\(isLab ? 4 : 6),"active_users":\(isLab ? 3 : 8),"max_users":64,"allow_anonymous":true,"server_time":"2026-12-27T05:00:00Z"}
            """
        } else if path.hasSuffix("/api/v1/server") {
            statusCode = 200
            body = """
            {"server_id":"srv-demo","name":"Demo Server","version":"1.0.0","protocol_version":"1","livekit_url":"\(MumboUIReferenceFixtures.liveKitURLString)","root_channel_id":"root","channel_count":\(Self.activeScenario == .sidebarCategories ? 8 : 3),"capabilities":{"server_audio_mix":true,"default_downlink_audio_mode":"mixed"}}
            """
        } else if path.hasSuffix("/api/v1/channels") && method == "GET" {
            statusCode = 200
            body = Self.channelsJSON(for: Self.activeScenario)
        } else if path.hasSuffix("/api/v1/presence") {
            statusCode = 200
            body = Self.presenceJSON(for: Self.activeScenario)
        } else if path.hasSuffix("/audio-mix/preferences") {
            statusCode = 200
            let channelID = Self.extractChannelID(from: path) ?? "studio-a"
            let isE2EE = channelID == "lobby-e2ee"
            let mode = isE2EE ? "direct" : "mixed"
            let reason = isE2EE ? "e2ee" : "default"
            let syncState = isE2EE ? "unavailable" : "applied"
            body = """
            {"channel_id":"\(channelID)","room_name":"mumbo-\(channelID)","listener_identity":"alex","mode":"\(mode)","reason":"\(reason)","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alex","sample_rate_hz":48000,"channels":2,"speakers":{"bob":{"volume":1.0,"muted":false,"split":true}},"revision":2,"applied_revision":2,"sync_state":"\(syncState)"}
            """
        } else if path.hasSuffix("/token") {
            statusCode = 200
            let isE2EE = path.contains("lobby-e2ee")
            let roomName = isE2EE ? "mumbo-lobby-e2ee" : "mumbo-studio-a"
            let channelID = isE2EE ? "lobby-e2ee" : "studio-a"
            let mixMode = isE2EE ? "direct" : "mixed"
            let mixReason = isE2EE ? "e2ee" : "default"
            body = """
            {"url":"\(MumboUIReferenceFixtures.liveKitURLString)","token":"\(MumboUIReferenceFixtures.syntheticTokenPlaceholder)","room_name":"\(roomName)","channel_id":"\(channelID)","identity":"alex","display_name":"Alex","e2ee_enabled":\(isE2EE ? "true" : "false"),"expires_at":"2026-12-28T00:00:00Z","audio_mix":{"mode":"\(mixMode)","reason":"\(mixReason)","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alex","sample_rate_hz":48000,"channels":2}}
            """
        } else if path.hasSuffix("/api/v1/direct-messages") && method == "GET" {
            statusCode = 200
            body = Self.directConversationsJSON()
        } else if path.hasSuffix("/messages") && method == "GET" {
            statusCode = 200
            let channelID = Self.extractChannelID(from: path) ?? "studio-a"
            body = Self.messagesJSON(for: channelID)
        } else if path.hasSuffix("/live/whip") && method == "POST" {
            statusCode = 201
            body = """
            {"ingress_id":"IN_demo1","channel_id":"studio-a","room_name":"mumbo-studio-a","participant_identity":"whip-demo","owner_identity":"alex","title":"Alex Synth Live","preset":"bypass","enable_transcoding":false,"whip_url":"\(MumboUIReferenceFixtures.whipURLString)","stream_key":"\(MumboUIReferenceFixtures.syntheticStreamKeyPlaceholder)","has_stream_key":true,"status":"pending","created_at":"2026-12-27T05:00:00Z","idle_expires_at":"15m"}
            """
        } else if path.hasSuffix("/live") && method == "GET" {
            statusCode = 200
            body = Self.liveJSON(for: path, scenario: Self.activeScenario)
        } else if path.contains("/api/v1/attachments/") && method == "GET" {
            statusCode = 200
            contentType = "image/png"
            let variant: Int
            if path.contains("att-photo-2") {
                variant = 1
            } else if path.contains("att-photo-3") {
                variant = 2
            } else {
                variant = 0
            }
            rawData = MumboReferenceCaptureContext.makeSyntheticPreviewPNG(width: 960, height: 600, dark: false, variant: variant)
            body = ""
        } else if path.contains("/profile") || path.contains("/avatar") {
            statusCode = 404
            body = #"{"error":{"code":"not_found","message":"Synthetic fixture omitted"}}"#
        } else {
            statusCode = 200
            body = "{}"
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: rawData ?? Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func channelsJSON(for scenario: MumboUIReferenceScenario) -> String {
        if scenario == .sidebarCategories {
            return """
            {"channels":[
              {"id":"root","parent_id":"","name":"Mumbo HQ","description":"Root hub","position":0,"max_users":64,"temporary":false,"has_password":false,"room_name":"mumbo-root","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"lobby","parent_id":"root","name":"Lobby","description":"Open voice channel","position":1,"max_users":24,"temporary":false,"has_password":false,"room_name":"mumbo-lobby","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"studio-a","parent_id":"root","name":"Studio A","description":"Password protected room","position":2,"max_users":12,"temporary":false,"has_password":true,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"voice-lounges","parent_id":"root","name":"Voice Lounges","description":"Category folder","position":3,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-voice-lounges","my_permissions":{"traverse":true,"enter":false,"speak":false,"text_message":false,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false},"created_at":"2026-12-27T00:00:00Z"},
              {"id":"chill-chat","parent_id":"voice-lounges","name":"Chill Chat","description":"Casual hangouts","position":4,"max_users":16,"temporary":false,"has_password":false,"room_name":"mumbo-chill-chat","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"scrim-room","parent_id":"voice-lounges","name":"Scrim Room","description":"Match practice","position":5,"max_users":10,"temporary":false,"has_password":false,"room_name":"mumbo-scrim-room","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"events","parent_id":"root","name":"Events","description":"Event category","position":6,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-events","my_permissions":{"traverse":true,"enter":false,"speak":false,"text_message":false,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false},"created_at":"2026-12-27T00:00:00Z"},
              {"id":"town-hall","parent_id":"events","name":"Town Hall","description":"All-hands stage","position":7,"max_users":100,"temporary":false,"has_password":false,"room_name":"mumbo-town-hall","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
              {"id":"mod-log","parent_id":"root","name":"Mod Log","description":"Restricted leaf","position":8,"max_users":8,"temporary":false,"has_password":false,"room_name":"mumbo-mod-log","my_permissions":{"traverse":true,"enter":false,"speak":false,"text_message":false,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false},"created_at":"2026-12-27T00:00:00Z"},
              {"id":"staff-only","parent_id":"root","name":"Staff Only","description":"Restricted leaf","position":9,"max_users":8,"temporary":false,"has_password":false,"room_name":"mumbo-staff-only","my_permissions":{"traverse":true,"enter":false,"speak":false,"text_message":false,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false},"created_at":"2026-12-27T00:00:00Z"}
            ]}
            """
        }

        return """
        {"channels":[
          {"id":"root","parent_id":"","name":"Mumbo HQ","description":"Demo root hub","position":0,"max_users":64,"temporary":false,"has_password":false,"room_name":"mumbo-root","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
          {"id":"studio-a","parent_id":"root","name":"Studio A","description":"Synthetic demo room","position":1,"max_users":16,"temporary":false,"has_password":false,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-27T00:00:00Z"},
          {"id":"lobby-e2ee","parent_id":"root","name":"Lobby (E2EE)","description":"Encrypted demo room","position":2,"max_users":16,"temporary":false,"has_password":false,"room_name":"mumbo-lobby-e2ee","allow_screen_share":true,"allow_video":false,"e2ee_enabled":true,"unread_count":3,"created_at":"2026-12-27T00:00:00Z"}
        ]}
        """
    }

    private static func presenceJSON(for scenario: MumboUIReferenceScenario) -> String {
        if scenario == .sidebarCategories {
            return """
            {"participants":[
              {"identity":"maya","display_name":"Maya","channel_id":"lobby","room_name":"mumbo-lobby","is_muted":false,"joined_at":"2026-12-27T04:55:00Z"},
              {"identity":"leo","display_name":"Leo","channel_id":"lobby","room_name":"mumbo-lobby","is_muted":true,"joined_at":"2026-12-27T04:56:00Z"},
              {"identity":"sam","display_name":"Sam","channel_id":"chill-chat","room_name":"mumbo-chill-chat","is_muted":false,"joined_at":"2026-12-27T04:58:00Z"}
            ]}
            """
        }
        return """
        {"participants":[
          {"identity":"maya","display_name":"Maya","channel_id":"studio-a","room_name":"mumbo-studio-a","is_muted":false,"joined_at":"2026-12-27T04:55:00Z"},
          {"identity":"bob","display_name":"Bob","channel_id":"studio-a","room_name":"mumbo-studio-a","is_muted":false,"joined_at":"2026-12-27T04:56:00Z"}
        ]}
        """
    }

    private static func directConversationsJSON() -> String {
        """
        {"conversations":[
          {"peer_identity":"maya","peer_display_name":"Maya","last_message_id":"dm-1","last_message_seq":1,"last_message_preview":"Can you send the stem bounce?","last_message_sender_identity":"maya","last_message_at":"2026-12-27T05:01:40Z","unread_count":1}
        ]}
        """
    }

    private static func extractChannelID(from path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let channelsIdx = parts.firstIndex(of: "channels"),
              channelsIdx + 1 < parts.count else {
            return nil
        }
        return parts[channelsIdx + 1]
    }

    private static func messagesJSON(for channelID: String) -> String {
        """
        {"messages":[
          {"id":"msg-6","seq":6,"client_msg_id":"c-6","scope":"channel","channel_id":"\(channelID)","sender_identity":"bob","sender_display_name":"Bob","body":"Here are the booth & synth rack shots from today's session:","format":"plain","attachment_ids":["att-photo-1","att-photo-2","att-photo-3"],"created_at":"2026-12-27T05:02:30Z","reactions":[{"emoji":"🔥","count":2,"reacted_by_me":true}]},
          {"id":"msg-5","seq":5,"client_msg_id":"c-5","scope":"channel","channel_id":"\(channelID)","sender_identity":"pat","sender_display_name":"Pat","body":"Got it, hopping into voice now.","format":"plain","reply_to_id":"msg-2","created_at":"2026-12-27T05:02:05Z","reactions":[{"emoji":"❤️","count":2,"reacted_by_me":false}]},
          {"id":"msg-4","seq":4,"client_msg_id":"c-4","scope":"channel","channel_id":"\(channelID)","sender_identity":"sam","sender_display_name":"Sam","body":"","format":"plain","created_at":"2026-12-27T05:01:30Z","deleted_at":"2026-12-27T05:01:50Z"},
          {"id":"msg-3","seq":3,"client_msg_id":"c-3","scope":"channel","channel_id":"\(channelID)","sender_identity":"alex","sender_display_name":"Alex","body":"Also dropped the EQ ceiling by 1.5 dB so the vocal cuts through cleanly.","format":"plain","created_at":"2026-12-27T05:01:05Z","edited_at":"2026-12-27T05:01:20Z","reactions":[{"emoji":"👍","count":3,"reacted_by_me":true}]},
          {"id":"msg-2","seq":2,"client_msg_id":"c-2","scope":"channel","channel_id":"\(channelID)","sender_identity":"alex","sender_display_name":"Alex","body":"Yes! Updated the bounce with softer compression on the intro.","format":"plain","reply_to_id":"msg-1","created_at":"2026-12-27T05:00:45Z","edited_at":"2026-12-27T05:01:10Z","reactions":[{"emoji":"👍","count":3,"reacted_by_me":true},{"emoji":"🎉","count":1,"reacted_by_me":false}]},
          {"id":"msg-1","seq":1,"client_msg_id":"c-1","scope":"channel","channel_id":"\(channelID)","sender_identity":"maya","sender_display_name":"Maya","body":"Are we still on for the acoustic mix review at 3pm?","format":"plain","created_at":"2026-12-27T05:00:00Z"}
        ],"has_more":false}
        """
    }

    private static func liveJSON(for path: String, scenario: MumboUIReferenceScenario) -> String {
        if path.contains("lobby-e2ee") {
            return """
            {"channel_id":"lobby-e2ee","room_name":"mumbo-lobby-e2ee","e2ee_enabled":true,"whip_available":false,"max_concurrent_streams":2,"active_count":0,"streams":[]}
            """
        }
        if scenario == .liveStage || scenario == .liveStageOndemand || scenario == .liveStageActiveStats {
            return """
            {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":2,"streams":[
              {"stream_id":"st-screen-1","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"screen_share","participant_identity":"bob","title":"Bob · Synth Workstation","status":"live","track_sid":"TR_screen","has_audio":true,"has_video":true},
              {"stream_id":"st-whip-1","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"whip","ingress_id":"IN_demo1","participant_identity":"whip-obs","owner_identity":"alex","title":"Alex Synth Live (OBS)","preset":"bypass","enable_transcoding":false,"status":"live","has_stream_key":true,"track_sid":"TR_whip","has_audio":true,"has_video":true}
            ]}
            """
        }
        return """
        {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}
        """
    }
}
#endif
