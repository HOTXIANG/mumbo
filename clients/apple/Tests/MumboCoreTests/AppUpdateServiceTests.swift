import Foundation
import MumboCore
import XCTest

private final class MockAppUpdateTransport: AppUpdateTransport, @unchecked Sendable {
    var manifestHandler: @Sendable (URL) async throws -> Data
    var downloadHandler: @Sendable (URL, URL, Int64, @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Void
    private let lock = NSLock()
    private(set) var requestedManifestURLs: [URL] = []
    private(set) var requestedDownloadURLs: [URL] = []

    init(
        manifestHandler: @escaping @Sendable (URL) async throws -> Data = { _ in Data() },
        downloadHandler: @escaping @Sendable (URL, URL, Int64, @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Void = { _, _, _, _ in }
    ) {
        self.manifestHandler = manifestHandler
        self.downloadHandler = downloadHandler
    }

    func fetchManifest(from url: URL, maxBytes: Int64) async throws -> Data {
        lock.lock()
        requestedManifestURLs.append(url)
        lock.unlock()
        return try await manifestHandler(url)
    }

    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        lock.lock()
        requestedDownloadURLs.append(url)
        lock.unlock()
        try await downloadHandler(url, destinationURL, maxBytes, onProgress)
    }
}

private final class MockMacOSUpdateInstaller: MacOSUpdateInstaller, @unchecked Sendable {
    var prepareResult: Result<URL, Error>?
    var verifyError: Error?
    var scheduleError: Error?
    private let lock = NSLock()
    private(set) var preparedCount = 0
    private(set) var verifiedCount = 0
    private(set) var scheduledCount = 0
    private(set) var lastScheduledTarget: URL?

    func prepareStagedBundle(
        from downloadedFileURL: URL,
        format: UpdateArtifactFormat,
        stagingDirectory: URL
    ) async throws -> URL {
        lock.lock()
        preparedCount += 1
        let override = prepareResult
        lock.unlock()
        if let override {
            return try override.get()
        }
        let appURL = stagingDirectory.appendingPathComponent("Mumbo-mock.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        return appURL
    }

    func verifyBundle(at bundleURL: URL, expectedBundleIdentifier: String?) async throws {
        lock.lock()
        verifiedCount += 1
        let err = verifyError
        lock.unlock()
        if let err {
            throw err
        }
    }

    func scheduleSwapAndRelaunch(
        stagedBundleURL: URL,
        targetBundleURL: URL,
        currentPID: Int32
    ) throws {
        lock.lock()
        scheduledCount += 1
        lastScheduledTarget = targetBundleURL
        let err = scheduleError
        lock.unlock()
        if let err {
            throw err
        }
    }
}

final class AppUpdateServiceTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var defaultsSuites: [String] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-update-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @MainActor
    private func makePreferences() -> MumboPreferencesStore {
        let suite = "com.mumbo.tests.updates.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        return MumboPreferencesStore(userDefaults: defaults)
    }

    private func repoRootURL() -> URL {
        // .../clients/apple/Tests/MumboCoreTests/AppUpdateServiceTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func sampleManifestJSON(
        channel: String = "stable",
        version: String = "0.2.0",
        minSupportedVersion: String? = "0.1.0",
        macSHA256: String,
        macSizeBytes: Int64,
        mirrorURLs: [String] = ["https://mirror.example.invalid/mumbo/releases/download/v0.2.0/Mumbo-0.2.0-macos-universal.dmg"]
    ) throws -> Data {
        var obj: [String: Any] = [
            "schema_version": 1,
            "channel": channel,
            "version": version,
            "tag": channel == "preview" ? "preview" : "v\(version)",
            "generated_at": "2026-12-27T00:00:00Z",
            "release_notes_url": "https://example.invalid/mumbo/releases/tag/v\(version)",
            "release_notes_markdown": "## Mumbo \(version)\n\nSynthetic test release.",
            "artifacts": [
                [
                    "platform": "macos",
                    "arch": "universal",
                    "format": "dmg",
                    "install_mode": "in_app_replace",
                    "url": "https://example.invalid/mumbo/releases/download/v\(version)/Mumbo-\(version)-macos-universal.dmg",
                    "mirror_urls": mirrorURLs,
                    "filename": "Mumbo-\(version)-macos-universal.dmg",
                    "sha256": macSHA256,
                    "size_bytes": macSizeBytes,
                    "min_os_version": "14.0",
                ],
                [
                    "platform": "ios",
                    "arch": "universal",
                    "format": "release_link",
                    "install_mode": "external_release_link",
                    "url": "https://example.invalid/mumbo/releases/tag/v\(version)",
                    "min_os_version": "17.0",
                ],
            ],
        ]
        if let minSupportedVersion {
            obj["min_supported_version"] = minSupportedVersion
        }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    // MARK: - Canonical Fixture Validation

    func testValidCanonicalSampleManifestFixturePasses() throws {
        let fixtureURL = repoRootURL()
            .appendingPathComponent("protocol/fixtures/update-manifest/manifest.sample.json")
        let data = try Data(contentsOf: fixtureURL)
        let manifest = try AppUpdateManifestValidator.parseAndValidate(data: data)

        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.channel, .stable)
        XCTAssertEqual(manifest.version, "0.2.0")
        XCTAssertEqual(manifest.artifacts.count, 6)

        let mac = AppUpdateManifestValidator.selectArtifact(from: manifest, platform: .macos, preferredArch: .arm64)
        XCTAssertEqual(mac?.format, .dmg)
        XCTAssertEqual(mac?.arch, .universal)
        XCTAssertEqual(mac?.installMode, .inAppReplace)

        let ios = AppUpdateManifestValidator.selectArtifact(from: manifest, platform: .ios, preferredArch: .arm64)
        XCTAssertEqual(ios?.installMode, .externalReleaseLink)
        XCTAssertNil(ios?.sha256)
        XCTAssertNil(ios?.filename)
        XCTAssertNil(ios?.sizeBytes)
    }

    func testAllCanonicalInvalidVectorsAreRejected() throws {
        let fixtureURL = repoRootURL()
            .appendingPathComponent("protocol/fixtures/update-manifest/invalid-cases.json")
        let data = try Data(contentsOf: fixtureURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 25)

        for vector in cases {
            let name = vector["name"] as? String ?? "<unnamed>"
            let manifestObj = try XCTUnwrap(vector["manifest"], "Missing manifest in vector \(name)")
            let manifestData = try JSONSerialization.data(withJSONObject: manifestObj)
            XCTAssertThrowsError(
                try AppUpdateManifestValidator.parseAndValidate(data: manifestData),
                "Expected invalid-cases vector '\(name)' to fail validation"
            )
        }
    }

    func testRejectsNullForbiddenFieldsOnExternalReleaseLink() throws {
        let obj: [String: Any] = [
            "schema_version": 1,
            "channel": "stable",
            "version": "0.2.0",
            "tag": "v0.2.0",
            "generated_at": "2026-12-27T00:00:00Z",
            "artifacts": [
                [
                    "platform": "ios",
                    "arch": "universal",
                    "format": "release_link",
                    "install_mode": "external_release_link",
                    "url": "https://example.invalid/mumbo/releases/tag/v0.2.0",
                    "sha256": NSNull(),
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        XCTAssertThrowsError(try AppUpdateManifestValidator.parseAndValidate(data: data))
    }

    // MARK: - SemVer 2.0.0

    func testSemVerParsingAndPrecedence() throws {
        XCTAssertNil(SemanticVersion(parsing: "v0.2.0"))
        XCTAssertNil(SemanticVersion(parsing: "01.0.0"))
        XCTAssertNil(SemanticVersion(parsing: "0.02.0"))
        XCTAssertNil(SemanticVersion(parsing: "0.2.0-01"))
        XCTAssertNil(SemanticVersion(parsing: "0.2"))
        XCTAssertNil(SemanticVersion(parsing: "0.2.0+"))
        XCTAssertNil(SemanticVersion(parsing: "0.2.0-"))

        let v100 = try XCTUnwrap(SemanticVersion(parsing: "1.0.0"))
        let v100BuildA = try XCTUnwrap(SemanticVersion(parsing: "1.0.0+20130313144700"))
        let v100BuildB = try XCTUnwrap(SemanticVersion(parsing: "1.0.0+exp.sha.5114f85"))
        XCTAssertEqual(v100BuildA, v100BuildB)
        XCTAssertFalse(v100BuildA < v100BuildB)

        let alpha = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-alpha"))
        let alpha1 = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-alpha.1"))
        let alphaBeta = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-alpha.beta"))
        let beta = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-beta"))
        let beta2 = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-beta.2"))
        let beta11 = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-beta.11"))
        let rc1 = try XCTUnwrap(SemanticVersion(parsing: "1.0.0-rc.1"))

        XCTAssertTrue(alpha < alpha1)
        XCTAssertTrue(alpha1 < alphaBeta)
        XCTAssertTrue(alphaBeta < beta)
        XCTAssertTrue(beta < beta2)
        XCTAssertTrue(beta2 < beta11)
        XCTAssertTrue(beta11 < rc1)
        XCTAssertTrue(rc1 < v100)
    }

    // MARK: - Preferences Persistence & Fallback

    @MainActor
    func testPreferencesPersistUpdateKeysAndFallbackSafely() throws {
        let suite = "com.mumbo.tests.updateprefs.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!

        let prefs1 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(prefs1.autoCheckForUpdatesEnabled)
        XCTAssertEqual(prefs1.updateChannel, .stable)
        XCTAssertEqual(prefs1.customUpdateManifestURL, "")
        XCTAssertNil(prefs1.skippedUpdateVersion)
        XCTAssertNil(prefs1.lastUpdateCheckTimestamp)

        prefs1.autoCheckForUpdatesEnabled = false
        prefs1.updateChannel = .preview
        prefs1.customUpdateManifestURL = "  https://mirror.example.invalid/mumbo/update-manifest.json  "
        prefs1.skippedUpdateVersion = "  0.2.0  "
        prefs1.lastUpdateCheckTimestamp = 1_700_000_000

        let prefs2 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs2.autoCheckForUpdatesEnabled)
        XCTAssertEqual(prefs2.updateChannel, .preview)
        XCTAssertEqual(prefs2.customUpdateManifestURL, "https://mirror.example.invalid/mumbo/update-manifest.json")
        XCTAssertEqual(prefs2.skippedUpdateVersion, "0.2.0")
        XCTAssertEqual(prefs2.lastUpdateCheckTimestamp, 1_700_000_000)

        // Malformed values fall back safely.
        defaults.set("nightly", forKey: "mumbo.prefs.updateChannel.v1")
        defaults.set("   ", forKey: "mumbo.prefs.skippedUpdateVersion.v1")
        defaults.set(-42.0, forKey: "mumbo.prefs.lastUpdateCheckTimestamp.v1")
        let prefs3 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(prefs3.updateChannel, .stable)
        XCTAssertNil(prefs3.skippedUpdateVersion)
        XCTAssertNil(prefs3.lastUpdateCheckTimestamp)
    }

    // MARK: - Manifest URL Resolution & Artifact Selection

    @MainActor
    func testResolveManifestURLAndMirrorOverrideValidation() throws {
        let prefs = makePreferences()
        let service = AppUpdateService(preferences: prefs, currentVersion: "0.1.0", platform: .macos)

        XCTAssertEqual(
            try service.resolveManifestURL(channel: .stable, customManifestURL: ""),
            AppUpdateDefaults.stableManifestURL
        )
        XCTAssertEqual(
            try service.resolveManifestURL(channel: .preview, customManifestURL: ""),
            AppUpdateDefaults.previewManifestURL
        )
        XCTAssertEqual(
            try service.resolveManifestURL(
                channel: .stable,
                customManifestURL: "https://mirror.example.invalid/releases/v0.2.0"
            ).absoluteString,
            "https://mirror.example.invalid/releases/v0.2.0/update-manifest.json"
        )
        XCTAssertEqual(
            try service.resolveManifestURL(
                channel: .stable,
                customManifestURL: "https://mirror.example.invalid/custom/manifest.json"
            ).absoluteString,
            "https://mirror.example.invalid/custom/manifest.json"
        )
        XCTAssertThrowsError(
            try service.resolveManifestURL(channel: .stable, customManifestURL: "http://mirror.example.invalid/m.json")
        )
        XCTAssertThrowsError(
            try service.resolveManifestURL(channel: .stable, customManifestURL: "https://user:pass@mirror.example.invalid/m.json")
        )
    }

    func testMacOSArtifactSelectionPrefersUniversalDMGThenArchDMGThenZip() {
        let sha = String(repeating: "a", count: 64)
        let manifest = UpdateManifest(
            channel: .stable,
            version: "0.2.0",
            tag: "v0.2.0",
            generatedAt: "2026-12-27T00:00:00Z",
            artifacts: [
                UpdateArtifact(platform: .macos, arch: .arm64, format: .zip, installMode: .inAppReplace, url: "https://example.invalid/a.zip", filename: "a.zip", sha256: sha, sizeBytes: 100),
                UpdateArtifact(platform: .macos, arch: .arm64, format: .dmg, installMode: .inAppReplace, url: "https://example.invalid/a.dmg", filename: "a.dmg", sha256: sha, sizeBytes: 100),
                UpdateArtifact(platform: .macos, arch: .universal, format: .zip, installMode: .inAppReplace, url: "https://example.invalid/u.zip", filename: "u.zip", sha256: sha, sizeBytes: 100),
                UpdateArtifact(platform: .macos, arch: .universal, format: .dmg, installMode: .inAppReplace, url: "https://example.invalid/u.dmg", filename: "u.dmg", sha256: sha, sizeBytes: 100),
            ]
        )

        let picked = AppUpdateManifestValidator.selectArtifact(from: manifest, platform: .macos, preferredArch: .arm64)
        XCTAssertEqual(picked?.filename, "u.dmg")
    }

    // MARK: - Download, Mirror Fallback, SHA-256 Verification & Cleanup

    @MainActor
    func testDownloadMirrorFallbackVerifiesSHA256AndStagesBundle() async throws {
        let stagingDir = try makeTempDir()
        let payload = Data("synthetic-macos-dmg-content".utf8)
        let digest = try MumboSHA256.hexDigest(of: payload)
        let manifestData = try sampleManifestJSON(
            version: "0.2.0",
            macSHA256: digest,
            macSizeBytes: Int64(payload.count)
        )

        let transport = MockAppUpdateTransport(
            manifestHandler: { _ in manifestData },
            downloadHandler: { url, dest, _, onProgress in
                if url.host == "example.invalid" {
                    throw AppUpdateError.downloadFailed(message: "HTTP 503")
                }
                try payload.write(to: dest)
                onProgress(Int64(payload.count), Int64(payload.count))
            }
        )
        let installer = MockMacOSUpdateInstaller()
        let prefs = makePreferences()
        let service = AppUpdateService(
            preferences: prefs,
            currentVersion: "0.1.0",
            platform: .macos,
            preferredArch: .arm64,
            stagingRootURL: stagingDir,
            targetBundleURL: stagingDir.appendingPathComponent("Mumbo.app"),
            transport: transport,
            installer: installer
        )

        let result = await service.checkForUpdates(manual: true, isVoiceActive: false)
        guard case let .updateAvailable(manifest, artifact, _, _) = result else {
            return XCTFail("Expected updateAvailable, got \(String(describing: result))")
        }

        await service.downloadAndVerifyUpdate(manifest: manifest, artifact: artifact, isVoiceActive: false)

        XCTAssertEqual(transport.requestedDownloadURLs.count, 2)
        XCTAssertEqual(transport.requestedDownloadURLs.last?.host, "mirror.example.invalid")
        XCTAssertEqual(installer.preparedCount, 1)
        XCTAssertEqual(installer.verifiedCount, 1)
        if case let .readyToInstall(readyManifest, _, _, deferred) = service.state {
            XCTAssertEqual(readyManifest.version, "0.2.0")
            XCTAssertFalse(deferred)
        } else {
            XCTFail("Expected readyToInstall, got \(service.state)")
        }
    }

    @MainActor
    func testDownloadSHA256MismatchDeletesStagingFileAndFails() async throws {
        let stagingDir = try makeTempDir()
        let expectedPayload = Data("good-payload".utf8)
        let corruptPayload = Data("evil-payload".utf8)
        let expectedDigest = try MumboSHA256.hexDigest(of: expectedPayload)
        let manifestData = try sampleManifestJSON(
            version: "0.2.0",
            macSHA256: expectedDigest,
            macSizeBytes: Int64(expectedPayload.count),
            mirrorURLs: []
        )

        let transport = MockAppUpdateTransport(
            manifestHandler: { _ in manifestData },
            downloadHandler: { _, dest, _, _ in
                try corruptPayload.write(to: dest)
            }
        )
        let installer = MockMacOSUpdateInstaller()
        let service = AppUpdateService(
            preferences: makePreferences(),
            currentVersion: "0.1.0",
            platform: .macos,
            stagingRootURL: stagingDir,
            transport: transport,
            installer: installer
        )

        guard case let .updateAvailable(manifest, artifact, _, _) = await service.checkForUpdates(manual: true) else {
            return XCTFail("Expected updateAvailable")
        }

        await service.downloadAndVerifyUpdate(manifest: manifest, artifact: artifact, isVoiceActive: false)

        XCTAssertEqual(installer.preparedCount, 0)
        if case let .failed(message, canRetry) = service.state {
            XCTAssertTrue(message.contains("SHA-256"))
            XCTAssertTrue(canRetry)
        } else {
            XCTFail("Expected failed state, got \(service.state)")
        }
        let leftoverFiles = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(leftoverFiles.isEmpty, "Corrupt staging file must be deleted: \(leftoverFiles)")
    }

    // MARK: - Active-Call Non-Interruption

    @MainActor
    func testActiveVoiceCallBlocksUnpromptedInstallUntilConfirmed() async throws {
        let stagingDir = try makeTempDir()
        let payload = Data("verified-dmg".utf8)
        let digest = try MumboSHA256.hexDigest(of: payload)
        let manifestData = try sampleManifestJSON(
            version: "0.2.0",
            macSHA256: digest,
            macSizeBytes: Int64(payload.count),
            mirrorURLs: []
        )

        let transport = MockAppUpdateTransport(
            manifestHandler: { _ in manifestData },
            downloadHandler: { _, dest, _, _ in try payload.write(to: dest) }
        )
        let installer = MockMacOSUpdateInstaller()
        var terminated = false
        let service = AppUpdateService(
            preferences: makePreferences(),
            currentVersion: "0.1.0",
            platform: .macos,
            stagingRootURL: stagingDir,
            targetBundleURL: stagingDir.appendingPathComponent("Mumbo.app"),
            transport: transport,
            installer: installer,
            requestTermination: { terminated = true }
        )

        XCTAssertFalse(service.canApplyImmediately(isVoiceActive: true))
        XCTAssertTrue(service.canApplyImmediately(isVoiceActive: false))

        guard case let .updateAvailable(manifest, artifact, _, _) = await service.checkForUpdates(manual: true, isVoiceActive: true) else {
            return XCTFail("Expected updateAvailable")
        }

        await service.downloadAndVerifyUpdate(manifest: manifest, artifact: artifact, isVoiceActive: true)

        XCTAssertThrowsError(try service.applyPreparedUpdate(isVoiceActive: true, userConfirmedInterruptingCall: false)) { err in
            XCTAssertEqual(err as? AppUpdateError, .activeCallBlockingInstall)
        }
        XCTAssertEqual(installer.scheduledCount, 0)
        XCTAssertFalse(terminated)

        // Explicit confirmation proceeds.
        try service.applyPreparedUpdate(isVoiceActive: true, userConfirmedInterruptingCall: true)
        XCTAssertEqual(installer.scheduledCount, 1)
        XCTAssertTrue(terminated)
    }

    // MARK: - Skipped Version & Rate Limiting

    @MainActor
    func testSkippedVersionSuppressesAutoCheckButNotManualOrMandatory() async throws {
        let sha = String(repeating: "c", count: 64)
        let optionalManifest = try sampleManifestJSON(version: "0.2.0", minSupportedVersion: "0.1.0", macSHA256: sha, macSizeBytes: 1024)
        let mandatoryManifest = try sampleManifestJSON(version: "0.3.0", minSupportedVersion: "0.2.0", macSHA256: sha, macSizeBytes: 1024)

        let transport = MockAppUpdateTransport(manifestHandler: { _ in optionalManifest })
        let prefs = makePreferences()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let service = AppUpdateService(
            preferences: prefs,
            currentVersion: "0.1.0",
            platform: .macos,
            autoCheckIntervalSeconds: 3600,
            transport: transport,
            nowProvider: { currentTime }
        )

        guard case .updateAvailable = await service.checkForUpdates(manual: true) else {
            return XCTFail("Expected updateAvailable")
        }
        service.skipCurrentUpdate()
        XCTAssertEqual(prefs.skippedUpdateVersion, "0.2.0")

        // Rate-limited auto check returns nil immediately.
        let throttled = await service.checkForUpdates(manual: false)
        XCTAssertNil(throttled)

        // After interval, auto check skips 0.2.0.
        currentTime = currentTime.addingTimeInterval(7200)
        let skipped = await service.checkForUpdates(manual: false)
        if case .skipped = skipped {
            // expected
        } else {
            XCTFail("Expected skipped, got \(String(describing: skipped))")
        }

        // Manual check still surfaces skipped version.
        let manual = await service.checkForUpdates(manual: true)
        if case .updateAvailable = manual {
            // expected
        } else {
            XCTFail("Expected manual updateAvailable, got \(String(describing: manual))")
        }

        // Mandatory update overrides skipped version on auto check.
        prefs.skippedUpdateVersion = "0.3.0"
        transport.manifestHandler = { _ in mandatoryManifest }
        currentTime = currentTime.addingTimeInterval(7200)
        let mandatory = await service.checkForUpdates(manual: false)
        if case let .updateAvailable(_, _, _, isMandatory) = mandatory {
            XCTAssertTrue(isMandatory)
        } else {
            XCTFail("Expected mandatory updateAvailable, got \(String(describing: mandatory))")
        }
    }

    // MARK: - iOS External Release Link

    @MainActor
    func testIOSResolvesExternalReleaseLinkAndNeverDownloads() async throws {
        let sha = String(repeating: "d", count: 64)
        let manifestData = try sampleManifestJSON(version: "0.2.0", macSHA256: sha, macSizeBytes: 1024)
        var openedURLs: [URL] = []

        let transport = MockAppUpdateTransport(manifestHandler: { _ in manifestData })
        let service = AppUpdateService(
            preferences: makePreferences(),
            currentVersion: "0.1.0",
            platform: .ios,
            transport: transport,
            openExternalURL: { url in
                openedURLs.append(url)
                return true
            }
        )

        guard case let .updateAvailable(manifest, artifact, _, _) = await service.checkForUpdates(manual: true) else {
            return XCTFail("Expected iOS updateAvailable")
        }
        XCTAssertEqual(artifact.installMode, .externalReleaseLink)
        XCTAssertTrue(service.openReleaseLink(for: artifact))
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://example.invalid/mumbo/releases/tag/v0.2.0"])

        await service.downloadAndVerifyUpdate(manifest: manifest, artifact: artifact, isVoiceActive: false)
        if case .failed = service.state {
            XCTAssertTrue(transport.requestedDownloadURLs.isEmpty)
        } else {
            XCTFail("iOS external link must refuse in-app binary download")
        }
    }

    // MARK: - Swap Script & Error Redaction

    func testSwapScriptQuotesPathsAndIncludesRollback() {
        let script = MacOSUpdateSwapPlanner.buildSwapScript(
            stagedBundlePath: "/tmp/Mumbo's dir/staged.app",
            targetBundlePath: "/Applications/Mumbo App.app",
            backupPath: "/Applications/.Mumbo App.app.backup",
            logPath: "/tmp/update.log",
            currentPID: 12345
        )
        XCTAssertTrue(script.contains("'/tmp/Mumbo'\"'\"'s dir/staged.app'"))
        XCTAssertTrue(script.contains("'/Applications/Mumbo App.app'"))
        XCTAssertTrue(script.contains("rolling back"))
        XCTAssertTrue(script.contains("/usr/bin/open -n \"$TARGET\""))
    }

    func testErrorRedactionStripsQueryStringsAndCredentials() {
        let redacted = AppUpdateService.redactSensitiveText(
            "Request failed for https://example.invalid/download/mumbo.dmg?token=secret123&sig=abc#frag"
        )
        XCTAssertFalse(redacted.contains("secret123"))
        XCTAssertFalse(redacted.contains("sig=abc"))
        XCTAssertTrue(redacted.contains("https://example.invalid/download/mumbo.dmg"))

        let summary = AppUpdateService.redactedURLSummary("https://user:pass@example.invalid/a/b?k=v")
        XCTAssertEqual(summary, "https://example.invalid/a/b")
    }

    // MARK: - Periodic 4 h Background Checks & Mandatory Hotfix Surfacing

    func testDefaultAutoCheckIntervalIsFourHours() {
        XCTAssertEqual(AppUpdateDefaults.defaultAutoCheckIntervalSeconds, 14_400)
    }

    @MainActor
    func testCheckForUpdatesIfStaleRespectsIntervalDisabledFlagAndVoiceCallPolicy() async throws {
        let sha = String(repeating: "e", count: 64)
        let optionalManifest = try sampleManifestJSON(
            version: "0.2.0",
            minSupportedVersion: "0.1.0",
            macSHA256: sha,
            macSizeBytes: 1024
        )
        let mandatoryManifest = try sampleManifestJSON(
            version: "0.3.0",
            minSupportedVersion: "0.2.0",
            macSHA256: sha,
            macSizeBytes: 1024
        )

        let transport = MockAppUpdateTransport(manifestHandler: { _ in optionalManifest })
        let prefs = makePreferences()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let service = AppUpdateService(
            preferences: prefs,
            currentVersion: "0.1.0",
            platform: .macos,
            transport: transport,
            nowProvider: { currentTime }
        )
        XCTAssertEqual(service.autoCheckIntervalSeconds, 14_400)

        // Disabled flag skips check completely.
        prefs.autoCheckForUpdatesEnabled = false
        let disabledResult = await service.checkForUpdatesIfStale(isVoiceActive: false, now: currentTime)
        XCTAssertNil(disabledResult)
        XCTAssertEqual(transport.requestedManifestURLs.count, 0)

        // First enabled stale check runs and surfaces update (silent during active voice call).
        prefs.autoCheckForUpdatesEnabled = true
        guard let voiceOptional = await service.checkForUpdatesIfStale(isVoiceActive: true, now: currentTime) else {
            return XCTFail("Expected optional update result")
        }
        XCTAssertFalse(AppUpdateService.shouldPresentUpdatePrompt(for: voiceOptional, isVoiceActive: true))
        XCTAssertTrue(AppUpdateService.shouldPresentUpdatePrompt(for: voiceOptional, isVoiceActive: false))
        XCTAssertFalse(service.isCurrentUpdateMandatory)
        XCTAssertNil(service.mandatoryUpdateNotice)
        XCTAssertEqual(transport.requestedManifestURLs.count, 1)

        // Just before 4 h elapses, wake/resume check is throttled.
        currentTime = currentTime.addingTimeInterval(14_399)
        let freshSkip = await service.checkForUpdatesIfStale(isVoiceActive: false, now: currentTime)
        XCTAssertNil(freshSkip)
        XCTAssertEqual(transport.requestedManifestURLs.count, 1)

        // At 4 h, wake/resume check runs and surfaces mandatory hotfix even during active voice call.
        prefs.skippedUpdateVersion = "0.3.0"
        transport.manifestHandler = { _ in mandatoryManifest }
        currentTime = currentTime.addingTimeInterval(1)
        guard let mandatoryResult = await service.checkForUpdatesIfStale(isVoiceActive: true, now: currentTime) else {
            return XCTFail("Expected mandatory update result")
        }
        XCTAssertTrue(AppUpdateService.shouldPresentUpdatePrompt(for: mandatoryResult, isVoiceActive: true))
        XCTAssertEqual(service.mandatoryUpdateNotice?.version, "0.3.0")
        XCTAssertEqual(service.mandatoryUpdateNotice?.minSupportedVersion, "0.2.0")
        XCTAssertTrue(service.isCurrentUpdateMandatory)

        // Calling skipCurrentUpdate() must NOT suppress a mandatory update.
        service.skipCurrentUpdate()
        XCTAssertTrue(service.isCurrentUpdateMandatory)
        if case let .updateAvailable(manifest, _, _, isMandatory) = service.state {
            XCTAssertEqual(manifest.version, "0.3.0")
            XCTAssertTrue(isMandatory)
        } else {
            XCTFail("Expected mandatory update to remain active after skip attempt")
        }

        // Calling skipCurrentUpdate() on a staged mandatory readyToInstall must NOT suppress it either.
        if case let .updateAvailable(manifest, artifact, _, _) = service.state {
            service.applyPreviewState(
                .readyToInstall(
                    manifest: manifest,
                    artifact: artifact,
                    stagedBundleURL: URL(fileURLWithPath: "/tmp/Mumbo-0.3.0.app"),
                    deferredForActiveCall: true
                )
            )
            service.skipCurrentUpdate()
            XCTAssertTrue(service.isCurrentUpdateMandatory)
        }
    }

    @MainActor
    func testPeriodicCheckSchedulerRepeatsAndCancelsCleanlyWhenDisabled() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var checks = 0
            var sleeps: [TimeInterval] = []
            func incCheck() { lock.lock(); checks += 1; lock.unlock() }
            func recordSleep(_ s: TimeInterval) { lock.lock(); sleeps.append(s); lock.unlock() }
            func snapshot() -> (Int, [TimeInterval]) {
                lock.lock()
                defer { lock.unlock() }
                return (checks, sleeps)
            }
        }

        let prefs = makePreferences()
        let counter = Counter()
        let done = expectation(description: "Scheduler stopped after disabling")

        let scheduler = AppUpdateCheckScheduler()
        scheduler.start(
            intervalSeconds: 14_400,
            initialDelaySeconds: 2.0,
            isEnabled: { prefs.autoCheckForUpdatesEnabled },
            performCheck: {
                counter.incCheck()
                if counter.snapshot().0 >= 2 {
                    prefs.autoCheckForUpdatesEnabled = false
                    done.fulfill()
                }
            },
            sleep: { seconds in
                counter.recordSleep(seconds)
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        )

        await fulfillment(of: [done], timeout: 2.0)
        // Give the loop one tick to observe disabled state and exit cleanly.
        try? await Task.sleep(nanoseconds: 20_000_000)
        let (checks, sleeps) = counter.snapshot()
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(sleeps.first, 2.0)
        XCTAssertTrue(sleeps.dropFirst().contains(14_400))
        XCTAssertFalse(scheduler.isRunning)
    }

    @MainActor
    func testPeriodicCheckSchedulerRestartDoesNotClobberIsRunning() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var firstGenRan = false
            var secondGenRan = false
            func markFirst() { lock.lock(); firstGenRan = true; lock.unlock() }
            func markSecond() { lock.lock(); secondGenRan = true; lock.unlock() }
            func snapshot() -> (Bool, Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (firstGenRan, secondGenRan)
            }
        }

        let counter = Counter()
        let secondRan = expectation(description: "Second scheduler generation executed check")
        let scheduler = AppUpdateCheckScheduler()

        // Start generation 1 with a cancellable sleep.
        scheduler.start(
            intervalSeconds: 14_400,
            initialDelaySeconds: 10.0,
            isEnabled: { true },
            performCheck: { counter.markFirst() },
            sleep: { _ in try await Task.sleep(nanoseconds: 500_000_000) }
        )
        XCTAssertTrue(scheduler.isRunning)

        // Immediately restart generation 2; generation 1's cancellation defer must NOT clear isRunning.
        scheduler.start(
            intervalSeconds: 14_400,
            initialDelaySeconds: 0.0,
            isEnabled: { true },
            performCheck: {
                counter.markSecond()
                secondRan.fulfill()
            },
            sleep: { _ in try await Task.sleep(nanoseconds: 500_000_000) }
        )
        XCTAssertTrue(scheduler.isRunning)

        await fulfillment(of: [secondRan], timeout: 2.0)
        // Wait briefly so generation 1's deferred cleanup has definitely executed.
        try? await Task.sleep(nanoseconds: 40_000_000)
        let (firstRan, didSecondRun) = counter.snapshot()
        XCTAssertFalse(firstRan)
        XCTAssertTrue(didSecondRun)
        XCTAssertTrue(scheduler.isRunning, "Canceled generation 1 must not clobber generation 2 isRunning flag")

        scheduler.stop()
        XCTAssertFalse(scheduler.isRunning)
    }
}
