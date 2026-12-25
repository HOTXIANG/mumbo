import Foundation
import XCTest
@testable import MumboCore

private final class MockVoiceModelDownloadTransport: VoiceModelDownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: Result<Data, Error>]
    private var _requestedURLs: [URL] = []

    init(responses: [String: Result<Data, Error>]) {
        self.responses = responses
    }

    var requestedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _requestedURLs
    }

    func download(
        from url: URL,
        to destinationFileURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        lock.lock()
        _requestedURLs.append(url)
        let response = responses[url.absoluteString]
        lock.unlock()

        guard let response else {
            throw VoiceModelDownloadError.downloadFailed(modelID: destinationFileURL.lastPathComponent, message: "404 Not Found")
        }
        switch response {
        case let .success(data):
            if Int64(data.count) > maxBytes {
                throw VoiceModelDownloadError.sizeLimitExceeded(actualBytes: Int64(data.count), maxBytes: maxBytes)
            }
            try data.write(to: destinationFileURL, options: .atomic)
            onProgress(Int64(data.count), Int64(data.count))
        case let .failure(error):
            throw error
        }
    }
}

final class VoiceEnhancementTests: XCTestCase {
    // MARK: - 5-Tier Enum & Backward-Compatible AudioProcessingConfig Decoding

    func testFiveTierEnumCodableAndADR0006Boundaries() throws {
        let expectedRawValues: [(VoiceEnhancementTier, String, VoiceEnhancementBVCLevel)] = [
            (.off, "off", .none),
            (.standard, "standard", .none),
            (.studioAI, "studio_ai", .l1),
            (.voiceLockBVC, "voice_lock_bvc", .l2a),
            (.voiceIsolationProTSE, "voice_isolation_pro_tse", .l2b)
        ]

        XCTAssertEqual(VoiceEnhancementTier.allCases.count, 5)
        for (tier, raw, bvc) in expectedRawValues {
            XCTAssertEqual(tier.rawValue, raw)
            XCTAssertEqual(tier.bvcLevel, bvc)
            XCTAssertFalse(tier.isCloudOnly)
            let encoded = try JSONEncoder().encode(tier)
            let decoded = try JSONDecoder().decode(VoiceEnhancementTier.self, from: encoded)
            XCTAssertEqual(decoded, tier)
        }

        XCTAssertEqual(VoiceEnhancementTier.off.mappedNoiseCancellationMode, .none)
        XCTAssertEqual(VoiceEnhancementTier.standard.mappedNoiseCancellationMode, .webrtcNS)
        XCTAssertEqual(VoiceEnhancementTier.studioAI.mappedNoiseCancellationMode, .pluginOptional)
        XCTAssertEqual(VoiceEnhancementTier.voiceLockBVC.mappedNoiseCancellationMode, .pluginOptional)
        XCTAssertEqual(VoiceEnhancementTier.voiceIsolationProTSE.mappedNoiseCancellationMode, .pluginOptional)
        XCTAssertTrue(VoiceEnhancementTier.voiceLockBVC.requiresLocalVoiceprint)
        XCTAssertTrue(VoiceEnhancementTier.voiceIsolationProTSE.requiresLocalVoiceprint)
        XCTAssertFalse(VoiceEnhancementTier.studioAI.requiresLocalVoiceprint)
    }

    func testLegacyAudioProcessingConfigJSONDecodesWithDefaultTier() throws {
        let legacyJSON = """
        {
          "profile": "voice",
          "noiseCancellationMode": "webrtc_ns",
          "echoCancellation": true,
          "noiseSuppression": true,
          "autoGainControl": true,
          "highpassFilter": false,
          "maxBitrateBps": 128000,
          "stereo": false,
          "dtx": true,
          "red": true
        }
        """
        let decoded = try JSONDecoder().decode(AudioProcessingConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.voiceEnhancementTier, .standard)
        XCTAssertTrue(decoded.inBandFEC)

        let legacyPrefsJSON = """
        {
          "targetBitrateBps": 192000,
          "hiResAudioEnabled": false,
          "voiceProcessingEnabled": true
        }
        """
        let decodedPrefs = try JSONDecoder().decode(UserAudioQualityPreferences.self, from: Data(legacyPrefsJSON.utf8))
        XCTAssertEqual(decodedPrefs.voiceEnhancementTier, .standard)
    }

    // MARK: - Hi-Res / Music Hi-Fi Auto-Bypass

    func testHiResAndMusicHiFiAutoBypass() {
        XCTAssertTrue(VoiceEnhancementPolicy.shouldBypassForHiRes(profile: .musicHiFi, hiResAudioEnabled: false))
        XCTAssertTrue(VoiceEnhancementPolicy.shouldBypassForHiRes(profile: .voice, hiResAudioEnabled: true))
        XCTAssertFalse(VoiceEnhancementPolicy.shouldBypassForHiRes(profile: .voice, hiResAudioEnabled: false))

        let hiResState = VoiceEnhancementPolicy.resolveRuntimeState(
            configuredTier: .voiceIsolationProTSE,
            profile: .voice,
            hiResAudioEnabled: true
        )
        XCTAssertTrue(hiResState.isBypassedForHiRes)
        XCTAssertEqual(hiResState.activeTier, .off)
        XCTAssertEqual(hiResState.fallbackReason, .hiResOrMusicBypass)
        XCTAssertEqual(hiResState.configuredTier, .voiceIsolationProTSE)

        let base = AudioProcessingConfig.preset(.voice)
        let appliedNeural = base.applyingUserPreferences(
            UserAudioQualityPreferences(
                targetBitrateBps: 128_000,
                hiResAudioEnabled: false,
                voiceProcessingEnabled: true,
                voiceEnhancementTier: .voiceLockBVC
            )
        )
        XCTAssertEqual(appliedNeural.voiceEnhancementTier, .voiceLockBVC)
        XCTAssertEqual(appliedNeural.noiseCancellationMode, .pluginOptional)
        XCTAssertFalse(appliedNeural.effectiveWebRTCNoiseSuppression)
        XCTAssertTrue(appliedNeural.echoCancellation)

        let appliedHiRes = base.applyingUserPreferences(
            UserAudioQualityPreferences(
                targetBitrateBps: 256_000,
                hiResAudioEnabled: true,
                voiceProcessingEnabled: true,
                voiceEnhancementTier: .voiceLockBVC
            )
        )
        XCTAssertEqual(appliedHiRes.voiceEnhancementTier, .off)
        XCTAssertEqual(appliedHiRes.noiseCancellationMode, .none)
        XCTAssertFalse(appliedHiRes.echoCancellation)
        XCTAssertFalse(appliedHiRes.effectivePostVADAGC)
    }

    // MARK: - Manifest Validation & RTF > 0.5 Hysteresis Watchdog

    func testManifestValidationRejectsUnsafeInputs() {
        XCTAssertTrue(VoiceModelManifest.default.isValid)
        XCTAssertTrue(VoiceModelValidation.isValidModelID("deepfilternet3.standard.48k"))
        XCTAssertFalse(VoiceModelValidation.isValidModelID("../escape"))
        XCTAssertFalse(VoiceModelValidation.isValidModelID("UpperCase.Model"))
        XCTAssertFalse(VoiceModelValidation.isValidSHA256Hex("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"))
        XCTAssertTrue(VoiceModelValidation.isValidSHA256Hex("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
        XCTAssertFalse(VoiceModelValidation.isValidHTTPSMirrorURL("http://models.example.invalid/v1/"))
        XCTAssertFalse(VoiceModelValidation.isValidHTTPSMirrorURL("https://user:pass@models.example.invalid/v1/"))
        XCTAssertTrue(VoiceModelValidation.isValidHTTPSMirrorURL("https://models.example.invalid/mumbo/voice/v1/"))
    }

    func testRTFWatchdogHysteresisDegradesAfterConsecutiveOverBudgetHops() {
        var watchdog = VoiceEnhancementRTFWatchdog(
            rtfThreshold: 0.5,
            recoveryRTFThreshold: 0.35,
            overBudgetHopsToDegrade: 3,
            underBudgetHopsToRecover: 4
        )
        let frameBudget = 0.010 // 10 ms hop

        // 2 over-budget hops followed by 1 under-budget hop must NOT degrade (resets streak).
        XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.007, frameBudgetSeconds: frameBudget, currentTier: .studioAI), .unchanged)
        XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.007, frameBudgetSeconds: frameBudget, currentTier: .studioAI), .unchanged)
        XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.002, frameBudgetSeconds: frameBudget, currentTier: .studioAI), .unchanged)
        XCTAssertFalse(watchdog.isDegraded)

        // 3 consecutive over-budget hops degrade from .voiceLockBVC -> .standard.
        XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.008, frameBudgetSeconds: frameBudget, currentTier: .voiceLockBVC), .unchanged)
        XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.008, frameBudgetSeconds: frameBudget, currentTier: .voiceLockBVC), .unchanged)
        let transition = watchdog.recordHop(processDurationSeconds: 0.008, frameBudgetSeconds: frameBudget, currentTier: .voiceLockBVC)
        if case let .degraded(from, to, rtf) = transition {
            XCTAssertEqual(from, .voiceLockBVC)
            XCTAssertEqual(to, .standard)
            XCTAssertGreaterThan(rtf, 0.5)
        } else {
            XCTFail("Expected .degraded transition, got \(transition)")
        }
        XCTAssertTrue(watchdog.isDegraded)

        // Sustained low RTF eventually signals .recoveredReady.
        for _ in 0..<3 {
            XCTAssertEqual(watchdog.recordHop(processDurationSeconds: 0.002, frameBudgetSeconds: frameBudget, currentTier: .voiceLockBVC), .unchanged)
        }
        let recovery = watchdog.recordHop(processDurationSeconds: 0.002, frameBudgetSeconds: frameBudget, currentTier: .voiceLockBVC)
        if case .recoveredReady = recovery {
            // Expected
        } else {
            XCTFail("Expected .recoveredReady, got \(recovery)")
        }
    }

    // MARK: - ModelDownloadManager (SHA-256 Success, Tamper Rejection, Mirror Fallback)

    @MainActor
    func testModelDownloadManagerVerifiesSHA256FallsBackToMirrorAndRejectsTampering() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-voice-models-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validPayload = Data("synthetic-neural-model-weights-v1".utf8)
        let validHash = try MumboSHA256.hexDigest(of: validPayload)
        let tamperedPayload = Data("tampered-neural-model-weights-v1!".utf8)

        let primaryURL = URL(string: "https://primary.example.invalid/mumbo/deepfilternet3.standard.48k.tar.gz")!
        let fallbackURL = URL(string: "https://fallback.example.invalid/mumbo/deepfilternet3.standard.48k.tar.gz")!

        let spec = VoiceModelSpec(
            id: "deepfilternet3.standard.48k",
            displayName: "DeepFilterNet3 Test",
            tier: .studioAI,
            sizeBytes: Int64(validPayload.count),
            sha256: validHash,
            downloadURL: primaryURL,
            fallbackMirrorURLs: [fallbackURL]
        )
        let manifest = VoiceModelManifest(models: [spec])

        // 1. Primary mirror fails -> fallback mirror succeeds + SHA-256 verified + 0600 permissions.
        let fallbackTransport = MockVoiceModelDownloadTransport(responses: [
            primaryURL.absoluteString: .failure(VoiceModelDownloadError.downloadFailed(modelID: spec.id, message: "503")),
            fallbackURL.absoluteString: .success(validPayload)
        ])
        let manager = ModelDownloadManager(
            manifest: manifest,
            modelsDirectoryURL: tempDir,
            transport: fallbackTransport
        )
        let installedURL = try await manager.downloadModel(spec)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedURL.path))
        XCTAssertTrue(manager.isInstalled(modelID: spec.id))
        XCTAssertEqual(manager.totalDiskUsageBytes, Int64(validPayload.count))
        XCTAssertEqual(fallbackTransport.requestedURLs, [primaryURL, fallbackURL])

        let attrs = try FileManager.default.attributesOfItem(atPath: installedURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Remove model and verify cleanup.
        try manager.removeModel(modelID: spec.id)
        XCTAssertFalse(manager.isInstalled(modelID: spec.id))
        XCTAssertEqual(manager.totalDiskUsageBytes, 0)

        // 2. Tampered payload must fail with .checksumMismatch and leave zero leftover files.
        let tamperTransport = MockVoiceModelDownloadTransport(responses: [
            primaryURL.absoluteString: .success(tamperedPayload)
        ])
        let tamperManager = ModelDownloadManager(
            manifest: manifest,
            modelsDirectoryURL: tempDir,
            transport: tamperTransport
        )
        do {
            _ = try await tamperManager.downloadModel(spec)
            XCTFail("Expected checksumMismatch error")
        } catch let err as VoiceModelDownloadError {
            XCTAssertEqual(err, .checksumMismatch(modelID: spec.id))
        }
        let leftoverFiles = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        XCTAssertTrue(leftoverFiles.isEmpty, "Expected no leftover files after tamper rejection, found \(leftoverFiles)")
    }

    // MARK: - MumboVoiceprintStore & Redaction

    func testVoiceprintStoreRoundTripPermissionsAndRedactedDescription() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-voiceprint-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let samples: [Float] = (0..<2048).map { sin(Float($0) * 0.05) * 0.4 }
        let embedding = MumboVoiceprintProfile.computeLocalEmbedding(fromNormalizedPCMFrames: samples, dimension: 192)
        let profile = MumboVoiceprintProfile(embedding: embedding, enrolledDurationSeconds: 6.5)

        // Description and debugDescription MUST be redacted and never leak raw float values.
        XCTAssertTrue(profile.description.contains("<redacted>"))
        XCTAssertTrue(profile.debugDescription.contains("<redacted>"))
        let firstVal = String(format: "%.4f", profile.embedding[0])
        XCTAssertFalse(profile.description.contains(firstVal))
        XCTAssertEqual(profile.cosineSimilarity(with: profile.embedding), 1.0, accuracy: 1e-4)

        let fileStore = MumboLocalFileVoiceprintStore(directoryURL: tempDir)
        XCTAssertFalse(fileStore.hasPrimaryVoiceprint())

        try fileStore.save(profile)
        XCTAssertTrue(fileStore.hasPrimaryVoiceprint())

        let loaded = try fileStore.loadPrimary()
        XCTAssertEqual(loaded?.profileID, profile.profileID)
        XCTAssertEqual(loaded?.dimension, 192)
        XCTAssertEqual(loaded?.versionHash, profile.versionHash)

        let storedFile = tempDir.appendingPathComponent("\(profile.profileID).voiceprint")
        let attrs = try FileManager.default.attributesOfItem(atPath: storedFile.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try fileStore.clearPrimary()
        XCTAssertFalse(fileStore.hasPrimaryVoiceprint())
        XCTAssertNil(try fileStore.loadPrimary())
    }

    // MARK: - MumboTargetSpeechAGC (Silence Freeze, Non-Finite Safety, Hi-Res Bypass)

    func testTargetSpeechAGCFreezesDuringSilenceAndSanitizesNonFiniteSamples() {
        let agc = MumboTargetSpeechAGC(config: .default, enabled: true)
        let frameCount = 480

        // 1. Quiet target speech (p_target = 0.95) boosts gain smoothly.
        var speechBuf = (0..<frameCount).map { sin(Float($0) * 0.1) * 0.04 }
        for _ in 0..<25 {
            speechBuf = (0..<frameCount).map { sin(Float($0) * 0.1) * 0.04 }
            speechBuf.withUnsafeMutableBufferPointer { ptr in
                var chPtr = ptr.baseAddress!
                withUnsafePointer(to: &chPtr) { chList in
                    _ = agc.processNonInterleavedInPlace(
                        channels: chList,
                        channelCount: 1,
                        frameCount: frameCount,
                        sampleRateHz: 48_000,
                        targetSpeechProbability: 0.95,
                        sampleScale: 1.0
                    )
                }
            }
        }
        let boostedGain = agc.appliedGain
        XCTAssertGreaterThan(boostedGain, 1.2)

        // 2. Low-probability background talker / silence MUST freeze gain (no noise pumping).
        var noiseBuf = (0..<frameCount).map { sin(Float($0) * 0.23) * 0.01 }
        noiseBuf.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                _ = agc.processNonInterleavedInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: frameCount,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 0.10,
                    sampleScale: 1.0
                )
            }
        }
        XCTAssertEqual(agc.appliedGain, boostedGain, accuracy: 1e-6)

        // 3. Non-finite samples (NaN, +Inf, -Inf) must be sanitized to finite outputs without crashing.
        var badBuf: [Float] = [Float.nan, Float.infinity, -Float.infinity, 0.2]
        badBuf.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                _ = agc.processNonInterleavedInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 0.9,
                    sampleScale: 1.0
                )
            }
        }
        XCTAssertTrue(badBuf.allSatisfy(\.isFinite))
        XCTAssertTrue(agc.appliedGain.isFinite)

        // 4. Hi-Res bypass returns 1.0 and leaves samples unmodified.
        agc.setBypassed(true)
        var hiResBuf: [Float] = [0.5, -0.5, 0.25, -0.25]
        let original = hiResBuf
        let bypassGain = hiResBuf.withUnsafeMutableBufferPointer { ptr -> Float in
            var chPtr = ptr.baseAddress!
            return withUnsafePointer(to: &chPtr) { chList in
                agc.processNonInterleavedInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 1.0,
                    sampleScale: 1.0
                )
            }
        }
        XCTAssertEqual(bypassGain, 1.0)
        XCTAssertEqual(hiResBuf, original)
    }

    // MARK: - Preferences Persistence

    @MainActor
    func testPreferencesStorePersistsTierAndMirrorURL() {
        let suiteName = "com.mumbo.voice-ai-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs1 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(prefs1.voiceEnhancementTier, .standard)
        XCTAssertEqual(prefs1.voiceModelMirrorURL, "")

        prefs1.voiceEnhancementTier = .voiceLockBVC
        prefs1.voiceModelMirrorURL = "  https://mirror.example.invalid/mumbo/  "

        let prefs2 = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(prefs2.voiceEnhancementTier, .voiceLockBVC)
        XCTAssertEqual(prefs2.voiceModelMirrorURL, "https://mirror.example.invalid/mumbo/")
        XCTAssertEqual(prefs2.audioQualityPreferences.voiceEnhancementTier, .voiceLockBVC)
    }
}
