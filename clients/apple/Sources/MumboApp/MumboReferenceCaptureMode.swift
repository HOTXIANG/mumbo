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

/// Owns the strictly offline synthetic dependencies and fail-closed WindowServer capture
/// coordinator for `MumboApp` UI-reference capture mode (`MUMBO_UI_REFERENCE_CAPTURE=1`).
@MainActor
final class MumboReferenceCaptureContext {
    let config: MumboUIReferenceCaptureConfig
    let defaultsSuiteName: String
    let userDefaults: UserDefaults
    let preferences: MumboPreferencesStore
    let mockTransport: MockVoiceTransport
    let rackManager: AudioPluginRackManager
    let store: MumboSessionStore
    let videoViewProvider = OfflinePlaceholderVideoViewProvider()

    private var hasStarted = false
    private var backdropWindow: NSWindow?

    init(config: MumboUIReferenceCaptureConfig) {
        self.config = config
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
    }

    func startCaptureIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        Task { @MainActor in
            await executeCapture()
        }
    }

    private func cleanupAndExit(code: Int32) -> Never {
        backdropWindow?.orderOut(nil)
        backdropWindow = nil
        userDefaults.removePersistentDomain(forName: defaultsSuiteName)
        NSApp.setActivationPolicy(.regular)
        exit(code)
    }

    private func failClosed(_ message: String, diagnostics: [String: Any] = [:]) -> Never {
        var payload: [String: Any] = [
            "error": message,
            "scenario": config.scenario.rawValue,
            "scheme": config.scheme.rawValue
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
        cleanupAndExit(code: 1)
    }

    private func executeCapture() async {
        let appearanceName: NSAppearance.Name = config.scheme == .dark ? .darkAqua : .aqua
        NSApp.appearance = NSAppearance(named: appearanceName)
        NSApp.setActivationPolicy(.regular)

        await seedScenarioState()

        // Allow SwiftUI scene layout to propagate before searching/focusing the target NSWindow.
        pumpEvents(duration: 0.25)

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

        let focusTarget = resolveFocusTarget(for: targetWindow)
        let focusAcquired = waitForFocus(window: focusTarget, parentWindow: targetWindow)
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

        for _ in 0..<max(1, config.settleIterations) {
            pumpEvents(duration: 0.06)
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

        let captureWindowNumber = focusTarget.windowNumber
        guard captureWindowNumber > 0 else {
            failClosed("Invalid target windowNumber: \(captureWindowNumber)")
        }

        let result = runScreencapture(windowNumber: captureWindowNumber, to: config.outputURL)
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

        let provenance: [String: Any] = [
            "scenario": config.scenario.rawValue,
            "scheme": config.scheme.rawValue,
            "scene": config.scenario.sceneName,
            "backdrop": config.backdrop.rawValue,
            "windowNumber": captureWindowNumber,
            "appIsActive": NSApp.isActive,
            "windowIsKey": focusTarget.isKeyWindow,
            "bytes": pngData.count,
            "macOSVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "method": "screencapture -x -o -l"
        ]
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
            pumpEvents(duration: 0.2)
            NotificationCenter.default.post(name: .mumboFocusSidebarSearch, object: nil)

        case .quickLook:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            pumpEvents(duration: 0.25)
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

        case .messageActions:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            pumpEvents(duration: 0.25)
            NotificationCenter.default.post(name: .mumboUIReferenceSetMessageComposerMode, object: "reply")

        case .liveStage:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            let screenTrack = RemoteVideoTrackInfo(
                id: "TR_screen",
                participantID: "bob",
                source: .screenShare,
                isSubscribed: true,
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
                isSubscribed: false,
                streamKind: .whipIngress,
                width: 1280,
                height: 720,
                fps: 30,
                hasAudioTrack: true
            )
            mockTransport.simulateRemoteVideoTrack(screenTrack)
            mockTransport.simulateRemoteVideoTrack(whipTrack)
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            _ = await store.watchLiveTrack(trackID: "TR_screen")
            store.focusStageTrack(trackID: "TR_screen")
            store.stageLayoutMode = .inline

        case .goLiveDirect:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "quickShare")
            store.isGoLiveSheetPresented = true

        case .goLiveWhip:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
            await store.refreshChannelLiveStreams(channelID: "studio-a")
            _ = await store.startWhipIngress(title: "Alex Synth Live", preset: .bypass)
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "whipStream")
            store.isGoLiveSheetPresented = true

        case .goLiveWhipE2EE:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "lobby-e2ee")
            mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: false))
            await store.refreshChannelLiveStreams(channelID: "lobby-e2ee")
            NotificationCenter.default.post(name: .mumboUIReferenceSelectChannel, object: "lobby-e2ee")
            NotificationCenter.default.post(name: .mumboUIReferenceSetGoLiveTab, object: "whipStream")
            store.isGoLiveSheetPresented = true

        case .preferencesAudio:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            pumpEvents(duration: 0.2)
            NotificationCenter.default.post(name: .mumboOpenAudioSettings, object: nil)

        case .audioMixer:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "studio-a")
            seedSyntheticAudioRack()
            pumpEvents(duration: 0.2)
            NotificationCenter.default.post(name: .mumboOpenAudioMixer, object: nil)

        case .sidebarCategories:
            await connectAndJoinStudio(bookmark: demoBookmark, targetChannelID: "lobby")
            mockTransport.participants = [
                MumboParticipant(id: "maya", displayName: "Maya", channelID: "lobby", talkingState: .talking, audioLevel: 0.65),
                MumboParticipant(id: "leo", displayName: "Leo", channelID: "lobby", isMuted: true, talkingState: .passive, audioLevel: 0.0)
            ]
        }
    }

    private func connectAndJoinStudio(bookmark: MumboServerBookmark, targetChannelID: String) async {
        await store.connect(to: bookmark, autoJoinRoot: false)
        if let target = store.channels.first(where: { $0.id == targetChannelID }) {
            await store.joinChannel(target, isUserInitiated: true)
            NotificationCenter.default.post(name: .mumboUIReferenceSelectChannel, object: target.id)
        } else if let first = store.channels.first {
            await store.joinChannel(first, isUserInitiated: true)
            NotificationCenter.default.post(name: .mumboUIReferenceSelectChannel, object: first.id)
        }
        mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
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
        let deadline = Date().addingTimeInterval(max(1.5, config.focusTimeoutSeconds))
        while Date() < deadline {
            if let window = findCandidateWindow() {
                return window
            }
            pumpEvents(duration: 0.08)
        }
        return findCandidateWindow()
    }

    private func findCandidateWindow() -> NSWindow? {
        switch config.scenario {
        case .quickLook:
            if QLPreviewPanel.sharedPreviewPanelExists(),
               let panel = QLPreviewPanel.shared(),
               panel.isVisible,
               panel.windowNumber > 0 {
                return panel
            }
            return nil

        case .audioMixer:
            return NSApp.windows.first { win in
                guard win.isVisible, win.windowNumber > 0, win !== backdropWindow else { return false }
                let idRaw = win.identifier?.rawValue.lowercased() ?? ""
                return idRaw.contains(MumboWindowID.audioMixer) || win.title == "Audio Plugin Mixer"
            }

        case .preferencesAudio:
            return NSApp.windows.first { win in
                guard win.isVisible, win.windowNumber > 0, win !== backdropWindow else { return false }
                let idRaw = win.identifier?.rawValue.lowercased() ?? ""
                let title = win.title.lowercased()
                return idRaw.contains("settings")
                    || idRaw.contains("preferences")
                    || title.contains("settings")
                    || title.contains("preferences")
                    || title == "audio"
            }

        default:
            return NSApp.windows.first { win in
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
        }
    }

    private func resolveFocusTarget(for targetWindow: NSWindow) -> NSWindow {
        switch config.scenario {
        case .goLiveDirect, .goLiveWhip, .goLiveWhipE2EE:
            let deadline = Date().addingTimeInterval(1.5)
            while targetWindow.attachedSheet == nil && Date() < deadline {
                pumpEvents(duration: 0.05)
            }
            return targetWindow.attachedSheet ?? targetWindow
        default:
            return targetWindow
        }
    }

    private func waitForFocus(window: NSWindow, parentWindow: NSWindow) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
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
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            pumpEvents(duration: 0.06)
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

    /// Generates an offline procedural PNG test fixture for Quick Look (NOT a UI screenshot).
    nonisolated static func makeSyntheticPreviewPNG(width: Int, height: Int, dark: Bool) -> Data {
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
        let colors = dark
            ? [
                CGColor(red: 0.08, green: 0.12, blue: 0.24, alpha: 1.0),
                CGColor(red: 0.18, green: 0.42, blue: 0.72, alpha: 1.0)
            ]
            : [
                CGColor(red: 0.80, green: 0.90, blue: 0.99, alpha: 1.0),
                CGColor(red: 0.35, green: 0.58, blue: 0.92, alpha: 1.0)
            ]
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: width, y: height),
                options: []
            )
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
        ctx.fillEllipse(in: CGRect(x: width / 6, y: height / 4, width: width / 2, height: height / 2))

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
            {"server_id":"srv-demo","name":"Demo Server","version":"1.0.0","protocol_version":"1","livekit_url":"\(MumboUIReferenceFixtures.liveKitURLString)","root_channel_id":"root","channel_count":\(Self.activeScenario == .sidebarCategories ? 8 : 3)}
            """
        } else if path.hasSuffix("/api/v1/channels") && method == "GET" {
            statusCode = 200
            body = Self.channelsJSON(for: Self.activeScenario)
        } else if path.hasSuffix("/api/v1/presence") {
            statusCode = 200
            body = Self.presenceJSON(for: Self.activeScenario)
        } else if path.hasSuffix("/token") {
            statusCode = 200
            let roomName = path.contains("lobby-e2ee") ? "mumbo-lobby-e2ee" : "mumbo-studio-a"
            let channelID = path.contains("lobby-e2ee") ? "lobby-e2ee" : "studio-a"
            body = """
            {"url":"\(MumboUIReferenceFixtures.liveKitURLString)","token":"\(MumboUIReferenceFixtures.syntheticTokenPlaceholder)","room_name":"\(roomName)","channel_id":"\(channelID)","identity":"alex","display_name":"Alex","expires_at":"2026-12-28T00:00:00Z"}
            """
        } else if path.hasSuffix("/messages") && method == "GET" {
            statusCode = 200
            body = Self.messagesJSON()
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
            rawData = MumboReferenceCaptureContext.makeSyntheticPreviewPNG(width: 960, height: 600, dark: false)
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
          {"id":"lobby-e2ee","parent_id":"root","name":"Lobby (E2EE)","description":"Encrypted demo room","position":2,"max_users":16,"temporary":false,"has_password":false,"room_name":"mumbo-lobby-e2ee","allow_screen_share":true,"allow_video":false,"e2ee_enabled":true,"created_at":"2026-12-27T00:00:00Z"}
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

    private static func messagesJSON() -> String {
        """
        {"messages":[
          {"id":"msg-4","seq":4,"client_msg_id":"c-4","scope":"channel","channel_id":"studio-a","sender_identity":"pat","sender_display_name":"Pat","body":"Got it, hopping into voice now.","format":"plain","reply_to_id":"msg-3","created_at":"2026-12-27T05:02:05Z","reactions":[{"emoji":"❤️","count":2,"reacted_by_me":false}]},
          {"id":"msg-3","seq":3,"client_msg_id":"c-3","scope":"channel","channel_id":"studio-a","sender_identity":"sam","sender_display_name":"Sam","body":"","format":"plain","created_at":"2026-12-27T05:01:30Z","deleted_at":"2026-12-27T05:01:50Z"},
          {"id":"msg-2","seq":2,"client_msg_id":"c-2","scope":"channel","channel_id":"studio-a","sender_identity":"alex","sender_display_name":"Alex","body":"Yes! Updated the bounce with softer compression on the intro.","format":"plain","reply_to_id":"msg-1","created_at":"2026-12-27T05:00:45Z","edited_at":"2026-12-27T05:01:10Z","reactions":[{"emoji":"👍","count":3,"reacted_by_me":true},{"emoji":"🎉","count":1,"reacted_by_me":false}]},
          {"id":"msg-1","seq":1,"client_msg_id":"c-1","scope":"channel","channel_id":"studio-a","sender_identity":"maya","sender_display_name":"Maya","body":"Are we still on for the acoustic mix review at 3pm?","format":"plain","created_at":"2026-12-27T05:00:00Z"}
        ],"has_more":false}
        """
    }

    private static func liveJSON(for path: String, scenario: MumboUIReferenceScenario) -> String {
        if path.contains("lobby-e2ee") {
            return """
            {"channel_id":"lobby-e2ee","room_name":"mumbo-lobby-e2ee","e2ee_enabled":true,"whip_available":false,"max_concurrent_streams":2,"active_count":0,"streams":[]}
            """
        }
        if scenario == .liveStage {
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
