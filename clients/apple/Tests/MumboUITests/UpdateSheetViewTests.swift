import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

final class UpdateSheetViewTests: XCTestCase {
    @MainActor
    private func makeFixtures(platform: UpdatePlatform = .macos) -> (MumboPreferencesStore, AppUpdateService, UpdateManifest, UpdateArtifact) {
        let suite = "com.mumbo.tests.updateui.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let service = AppUpdateService(
            preferences: prefs,
            currentVersion: "0.1.0",
            platform: platform,
            nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let macArtifact = UpdateArtifact(
            platform: .macos,
            arch: .universal,
            format: .dmg,
            installMode: .inAppReplace,
            url: "https://example.invalid/mumbo/releases/download/v0.2.0/Mumbo-0.2.0-macos-universal.dmg",
            filename: "Mumbo-0.2.0-macos-universal.dmg",
            sha256: "3333333333333333333333333333333333333333333333333333333333333333",
            sizeBytes: 67_108_864,
            minOSVersion: "14.0"
        )
        let iosArtifact = UpdateArtifact(
            platform: .ios,
            arch: .universal,
            format: .releaseLink,
            installMode: .externalReleaseLink,
            url: "https://example.invalid/mumbo/releases/tag/v0.2.0",
            minOSVersion: "17.0"
        )
        let manifest = UpdateManifest(
            channel: .stable,
            version: "0.2.0",
            tag: "v0.2.0",
            generatedAt: "2026-12-27T00:00:00Z",
            minSupportedVersion: "0.1.0",
            releaseNotesURL: "https://example.invalid/mumbo/releases/tag/v0.2.0",
            releaseNotesMarkdown: """
            ## What's New in 0.2.0

            - Added Apple-first in-app update checker with SHA-256 verification.
            - Added Stable and Preview release channels.
            - Active voice calls are never interrupted automatically.
            """,
            artifacts: [macArtifact, iosArtifact]
        )
        return (prefs, service, manifest, platform == .ios ? iosArtifact : macArtifact)
    }

    @MainActor
    func testFormattingHelpersCoverAllUpdateStates() {
        let (_, service, manifest, macArtifact) = makeFixtures(platform: .macos)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(UpdateUIFormatting.channelBadgeTitle(for: .stable), "Stable")
        XCTAssertEqual(UpdateUIFormatting.channelBadgeTitle(for: .preview), "Preview")
        XCTAssertEqual(UpdateUIFormatting.shortSHA256(macArtifact.sha256), "333333333333…")
        XCTAssertEqual(UpdateUIFormatting.shortSHA256("short"), nil)

        XCTAssertTrue(UpdateUIFormatting.statusSummary(for: .upToDate(currentVersion: "0.1.0", checkedAt: now), lastCheckedAt: now).contains("0.1.0"))
        XCTAssertTrue(UpdateUIFormatting.statusSummary(for: .updateAvailable(manifest: manifest, artifact: macArtifact, currentVersion: "0.1.0", isMandatory: false), lastCheckedAt: now).contains("0.2.0"))
        XCTAssertTrue(UpdateUIFormatting.statusSummary(for: .downloading(manifest: manifest, artifact: macArtifact, progress: 0.42, receivedBytes: 42, totalBytes: 100), lastCheckedAt: now).contains("42%"))
        XCTAssertTrue(UpdateUIFormatting.statusSummary(for: .readyToInstall(manifest: manifest, artifact: macArtifact, stagedBundleURL: URL(fileURLWithPath: "/tmp/Mumbo.app"), deferredForActiveCall: true), lastCheckedAt: now).contains("paused for active call"))
        XCTAssertTrue(UpdateUIFormatting.statusSummary(for: .failed(message: "Network timeout", canRetry: true), lastCheckedAt: now).contains("Network timeout"))
        _ = service
    }

    @MainActor
    func testUpdateSheetViewRendersAllStatesOffline() {
        let (_, service, manifest, artifact) = makeFixtures(platform: .macos)
        let states: [UpdateInstallState] = [
            .idle,
            .checking,
            .upToDate(currentVersion: "0.1.0", checkedAt: Date(timeIntervalSince1970: 1_700_000_000)),
            .updateAvailable(manifest: manifest, artifact: artifact, currentVersion: "0.1.0", isMandatory: false),
            .downloading(manifest: manifest, artifact: artifact, progress: 0.62, receivedBytes: 41_607_495, totalBytes: 67_108_864),
            .verifying(manifest: manifest, artifact: artifact),
            .readyToInstall(manifest: manifest, artifact: artifact, stagedBundleURL: URL(fileURLWithPath: "/tmp/Mumbo.app"), deferredForActiveCall: true),
            .installing(manifest: manifest, version: "0.2.0"),
            .failed(message: "SHA-256 verification failed", canRetry: true),
        ]

        for state in states {
            service.applyPreviewState(state)
            let view = UpdateSheetView(updateService: service, isVoiceActive: state == .readyToInstall(manifest: manifest, artifact: artifact, stagedBundleURL: URL(fileURLWithPath: "/tmp/Mumbo.app"), deferredForActiveCall: true))
            let renderer = ImageRenderer(content: view.frame(width: 480, height: 380))
            XCTAssertNotNil(renderer.cgImage, "Expected renderable snapshot for state \(state)")
        }
    }

    @MainActor
    func testIOSReleaseLinkSheetRendersOffline() {
        let (_, service, manifest, iosArtifact) = makeFixtures(platform: .ios)
        service.applyPreviewState(
            .updateAvailable(manifest: manifest, artifact: iosArtifact, currentVersion: "0.1.0", isMandatory: false)
        )
        let view = UpdateSheetView(updateService: service, isVoiceActive: false)
        let renderer = ImageRenderer(content: view.frame(width: 390, height: 500))
        XCTAssertNotNil(renderer.cgImage)
    }

    @MainActor
    func testMandatoryHotfixSheetAndBannerRenderOffline() {
        let (_, service, manifest, artifact) = makeFixtures(platform: .macos)
        let mandatoryManifest = UpdateManifest(
            channel: .stable,
            version: "0.3.0",
            tag: "v0.3.0",
            generatedAt: "2026-12-30T00:00:00Z",
            minSupportedVersion: "0.2.0",
            releaseNotesURL: manifest.releaseNotesURL,
            releaseNotesMarkdown: "## Mandatory Security Hotfix 0.3.0\n\nPlease upgrade immediately.",
            artifacts: [artifact]
        )
        service.applyPreviewState(
            .updateAvailable(
                manifest: mandatoryManifest,
                artifact: artifact,
                currentVersion: "0.1.0",
                isMandatory: true
            )
        )
        XCTAssertTrue(service.isCurrentUpdateMandatory)
        XCTAssertEqual(service.mandatoryUpdateNotice?.minSupportedVersion, "0.2.0")

        for activeCall in [false, true] {
            let sheet = UpdateSheetView(updateService: service, isVoiceActive: activeCall)
            let sheetRenderer = ImageRenderer(content: sheet.frame(width: 480, height: 480))
            XCTAssertNotNil(sheetRenderer.cgImage)

            if let notice = service.mandatoryUpdateNotice {
                let banner = MandatoryUpdateBannerView(
                    notice: notice,
                    isVoiceActive: activeCall,
                    onViewUpdate: {}
                )
                let bannerRenderer = ImageRenderer(content: banner.frame(width: 680, height: 64))
                XCTAssertNotNil(bannerRenderer.cgImage)
            }
        }
    }

    #if os(macOS)
    @MainActor
    func testCaptureInAppUpdateReferenceScreenshots() throws {
        guard ProcessInfo.processInfo.environment["MUMBO_CAPTURE_UPDATE_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Set MUMBO_CAPTURE_UPDATE_SCREENSHOTS=1 to capture focused WindowServer reference screenshots.")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outDir = repoRoot.appendingPathComponent("docs/ui-reference/in-app-updates/screenshots", isDirectory: true)
        let harness = MacReferenceScreenshotHarness()

        let (_, service, manifest, artifact) = makeFixtures(platform: .macos)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let options = MacReferenceCaptureOptions(
                size: NSSize(width: 480, height: 420),
                scheme: scheme,
                styleMask: [.titled, .closable, .fullSizeContentView]
            )

            service.applyPreviewState(
                .updateAvailable(
                    manifest: manifest,
                    artifact: artifact,
                    currentVersion: "0.1.0",
                    isMandatory: false
                )
            )
            try harness.capture(
                UpdateSheetView(updateService: service, isVoiceActive: false),
                to: outDir.appendingPathComponent("update-available-\(suffix).png"),
                options: options
            )

            service.applyPreviewState(
                .readyToInstall(
                    manifest: manifest,
                    artifact: artifact,
                    stagedBundleURL: URL(fileURLWithPath: "/tmp/Mumbo-0.2.0.app"),
                    deferredForActiveCall: true
                )
            )
            try harness.capture(
                UpdateSheetView(updateService: service, isVoiceActive: true),
                to: outDir.appendingPathComponent("update-ready-active-call-\(suffix).png"),
                options: options
            )
        }
    }
    #endif
}
