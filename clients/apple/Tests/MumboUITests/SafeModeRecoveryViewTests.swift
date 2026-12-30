import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

final class SafeModeRecoveryViewTests: XCTestCase {
    private var defaultsSuites: [String] = []
    private var tempDirs: [URL] = []

    override func tearDown() {
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "com.mumbo.tests.safemodeui.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-safemode-ui-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @MainActor
    private func makeContext(includeBreadcrumb: Bool = true) -> MumboSafeModeRecoveryContext {
        let crashGuard = MumboStartupCrashGuardSnapshot(
            shouldEnterSafeMode: true,
            uncleanExitCount: 2,
            threshold: 2,
            stabilityWindowSeconds: 15,
            lastUncleanLaunchAgeSeconds: 4.2,
            preservesKeychainCredentials: true
        )
        let audioRack = MumboAudioPluginStartupRecoveryContext(
            shouldOfferSafeMode: true,
            pendingTrackKeys: ["mic", "bus_1"]
        )
        let breadcrumb: MumboCrashBreadcrumb? = includeBreadcrumb
            ? MumboCrashBreadcrumb(
                timestampISO8601: "2026-12-30T05:12:00.000Z",
                appVersion: "0.1.0",
                buildNumber: "100",
                platform: "macos",
                osVersion: "macOS 27.3.1",
                exceptionName: "NSInvalidArgumentException",
                reason: "Synthetic crash fixture with token=should-never-appear",
                callStackSymbols: [
                    "0   CoreFoundation   0x0000000180012345 __exceptionPreprocess + 176",
                    "1   libobjc.A.dylib  0x0000000180023456 objc_exception_throw + 88",
                    "2   MumboApp         0x0000000100004567 MumboSyntheticFrame + 42"
                ]
            )
            : nil

        return MumboSafeModeRecoveryContext(
            crashGuard: crashGuard,
            audioRack: audioRack,
            lastCrashBreadcrumb: breadcrumb
        )
    }

    @MainActor
    private func makePreferencesFixtures() throws -> (
        MumboSessionStore,
        MumboPreferencesStore,
        AudioPluginRackManager,
        AppUpdateService,
        MumboDiagnosticsLogBuffer,
        MumboStartupCrashGuard,
        MumboCrashBreadcrumbRecorder,
        UpdateManifest,
        UpdateArtifact
    ) {
        let defaults = makeDefaults()
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)
        let updateService = AppUpdateService(
            preferences: prefs,
            currentVersion: "0.1.0",
            platform: .macos,
            nowProvider: { Date(timeIntervalSince1970: 1_767_070_000) }
        )
        let logBuffer = MumboDiagnosticsLogBuffer(
            capacity: 32,
            policy: MumboLogPolicy(defaultLevel: .debug),
            timestampProvider: { Date(timeIntervalSince1970: 1_767_070_000) }
        )
        logBuffer.log(
            level: .warning,
            category: .session,
            message: "Synthetic diagnostic entry token=hidden-secret peer_id=peer-99",
            metadata: ["channel_id": "lobby"]
        )
        let guardStore = MumboStartupCrashGuard(userDefaults: defaults)
        let dir = try makeTempDir()
        let recorder = MumboCrashBreadcrumbRecorder(
            fileURL: dir.appendingPathComponent("last-crash-breadcrumb.json"),
            appVersion: "0.1.0",
            buildNumber: "100",
            platform: "macos",
            osVersion: "macOS 27.3.1",
            timestampProvider: { Date(timeIntervalSince1970: 1_767_070_000) }
        )
        recorder.recordException(
            name: "NSInvalidArgumentException",
            reason: "Synthetic crash fixture dm_body=\"hidden dm\"",
            callStackSymbols: ["0 MumboApp 0x100 SyntheticFrame + 16"]
        )

        let artifact = UpdateArtifact(
            platform: .macos,
            arch: .universal,
            format: .dmg,
            installMode: .inAppReplace,
            url: "https://example.invalid/mumbo/releases/download/v0.3.0/Mumbo-0.3.0-macos-universal.dmg",
            filename: "Mumbo-0.3.0-macos-universal.dmg",
            sha256: String(repeating: "a", count: 64),
            sizeBytes: 67_108_864,
            minOSVersion: "14.0"
        )
        let manifest = UpdateManifest(
            channel: .stable,
            version: "0.3.0",
            tag: "v0.3.0",
            generatedAt: "2026-12-30T00:00:00Z",
            minSupportedVersion: "0.2.0",
            releaseNotesURL: "https://example.invalid/mumbo/releases/tag/v0.3.0",
            releaseNotesMarkdown: """
            ## Required Security Hotfix 0.3.0

            - Fixes a critical startup crash affecting macOS 14+ and iOS 17+.
            - Active voice calls are never interrupted without your confirmation.
            """,
            artifacts: [artifact]
        )

        return (store, prefs, rack, updateService, logBuffer, guardStore, recorder, manifest, artifact)
    }

    @MainActor
    func testSafeModeRecoveryViewRendersWithAllActionsOffline() throws {
        let (_, _, _, updateService, logBuffer, guardStore, recorder, _, _) = try makePreferencesFixtures()
        let contexts = [makeContext(includeBreadcrumb: true), makeContext(includeBreadcrumb: false)]

        for ctx in contexts {
            // Confirm breadcrumb is redacted inside the recovery context.
            if let reason = ctx.lastCrashBreadcrumb?.reason {
                XCTAssertFalse(reason.contains("should-never-appear"))
            }

            let view = SafeModeRecoveryView(
                context: ctx,
                updateService: updateService,
                isVoiceActive: false,
                buildDiagnosticsJSON: {
                    MumboDiagnosticsBundleBuilder.makeBundleJSON(
                        logBuffer: logBuffer,
                        crashBreadcrumb: ctx.lastCrashBreadcrumb,
                        crashBreadcrumbRecorder: recorder,
                        startupCrashGuard: guardStore,
                        safeModeActive: true,
                        updateService: updateService,
                        appVersion: "0.1.0",
                        buildNumber: "100"
                    )
                },
                onStartSafeMode: {},
                onCheckForUpdates: {},
                onContinueNormally: {},
                onClearCrashBreadcrumb: {}
            )

            let macRenderer = ImageRenderer(content: view.frame(width: 520, height: 500))
            XCTAssertNotNil(macRenderer.cgImage)

            let iosRenderer = ImageRenderer(content: view.frame(width: 390, height: 640))
            XCTAssertNotNil(iosRenderer.cgImage)
        }
    }

    @MainActor
    func testDiagnosticsBundleBuilderAndAboutTabRenderOffline() throws {
        let (store, prefs, rack, updateService, logBuffer, guardStore, recorder, _, _) = try makePreferencesFixtures()

        let json = MumboDiagnosticsBundleBuilder.makeBundleJSON(
            logBuffer: logBuffer,
            crashBreadcrumbRecorder: recorder,
            startupCrashGuard: guardStore,
            safeModeActive: true,
            updateService: updateService,
            appVersion: "0.1.0",
            buildNumber: "100"
        )
        XCTAssertFalse(json.contains("hidden-secret"))
        XCTAssertFalse(json.contains("peer-99"))
        XCTAssertFalse(json.contains("hidden dm"))
        let decoded = try JSONDecoder().decode(MumboDiagnosticsBundle.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertTrue(decoded.metadata.safeModeActive)
        XCTAssertTrue(decoded.metadata.hasCrashBreadcrumb)
        XCTAssertEqual(decoded.metadata.entryCount, 1)

        let aboutView = PreferencesView(
            store: store,
            preferences: prefs,
            rackManager: rack,
            logBuffer: logBuffer,
            startupCrashGuard: guardStore,
            crashBreadcrumbRecorder: recorder,
            initialTab: .about,
            updateService: updateService
        )
        #if os(macOS)
        let hostingView = NSHostingView(rootView: aboutView.frame(width: 620, height: 600))
        hostingView.frame = NSRect(x: 0, y: 0, width: 620, height: 600)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hostingView.fittingSize.width, 0)
        XCTAssertGreaterThan(hostingView.fittingSize.height, 0)
        #else
        let hostingController = UIHostingController(rootView: aboutView)
        XCTAssertNotNil(hostingController.view)
        #endif
    }

    #if os(macOS)
    @MainActor
    func testCaptureReliabilityReferenceScreenshots() throws {
        guard ProcessInfo.processInfo.environment["MUMBO_CAPTURE_RELIABILITY_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Set MUMBO_CAPTURE_RELIABILITY_SCREENSHOTS=1 to capture focused WindowServer reference screenshots.")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outDir = repoRoot.appendingPathComponent(
            "docs/ui-reference/reliability-and-ota-diagnostics/screenshots",
            isDirectory: true
        )
        let harness = MacReferenceScreenshotHarness()

        let (store, prefs, rack, updateService, logBuffer, guardStore, recorder, manifest, artifact) =
            try makePreferencesFixtures()
        let recoveryContext = makeContext(includeBreadcrumb: true)

        updateService.applyPreviewState(
            .updateAvailable(
                manifest: manifest,
                artifact: artifact,
                currentVersion: "0.1.0",
                isMandatory: true
            )
        )

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let suffix = scheme == .dark ? "dark" : "light"

            try harness.capture(
                SafeModeRecoveryView(
                    context: recoveryContext,
                    updateService: updateService,
                    isVoiceActive: false,
                    buildDiagnosticsJSON: {
                        MumboDiagnosticsBundleBuilder.makeBundleJSON(
                            logBuffer: logBuffer,
                            crashBreadcrumb: recoveryContext.lastCrashBreadcrumb,
                            crashBreadcrumbRecorder: recorder,
                            startupCrashGuard: guardStore,
                            safeModeActive: true,
                            updateService: updateService,
                            appVersion: "0.1.0",
                            buildNumber: "100"
                        )
                    },
                    onClearCrashBreadcrumb: {}
                ),
                to: outDir.appendingPathComponent("safe-mode-recovery-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 580, height: 500),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView]
                )
            )

            try harness.capture(
                UpdateSheetView(updateService: updateService, isVoiceActive: true),
                to: outDir.appendingPathComponent("mandatory-update-active-call-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 480, height: 540),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView]
                )
            )

            if let notice = updateService.mandatoryUpdateNotice {
                try harness.capture(
                    VStack(spacing: 0) {
                        MandatoryUpdateBannerView(
                            notice: notice,
                            isVoiceActive: true,
                            onViewUpdate: {}
                        )
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(scheme == .dark ? Color.black.opacity(0.88) : Color.white),
                    to: outDir.appendingPathComponent("mandatory-update-banner-\(suffix).png"),
                    options: MacReferenceCaptureOptions(
                        size: NSSize(width: 680, height: 110),
                        scheme: scheme,
                        styleMask: [.titled, .closable, .fullSizeContentView]
                    )
                )
            }

            try harness.capture(
                PreferencesView(
                    store: store,
                    preferences: prefs,
                    rackManager: rack,
                    logBuffer: logBuffer,
                    startupCrashGuard: guardStore,
                    crashBreadcrumbRecorder: recorder,
                    initialTab: .about,
                    updateService: updateService
                ),
                to: outDir.appendingPathComponent("preferences-about-diagnostics-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 660, height: 680),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView]
                )
            )
        }
    }
    #endif
}
