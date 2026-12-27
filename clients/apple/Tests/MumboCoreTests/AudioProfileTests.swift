import Foundation
import XCTest
@testable import MumboCore

private final class StubNoiseCancellationProvider: NoiseCancellationProvider, @unchecked Sendable {
    let providerID: String
    let displayName: String
    let isCloudOnly: Bool
    let isAvailable: Bool

    init(
        providerID: String = "stub.nc",
        displayName: String = "Stub NC",
        isCloudOnly: Bool = false,
        isAvailable: Bool = true
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.isCloudOnly = isCloudOnly
        self.isAvailable = isAvailable
    }

    func prepare(sampleRateHz: Int, channels: Int) throws {}
    func processInPlace(channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int, frameCount: Int) {}
    func reset() {}
}

final class AudioProfileTests: XCTestCase {
    func testChannelAudioProfilePresetsAndDAWSafety() {
        let voice = ChannelAudioProfile.voice.preset
        XCTAssertEqual(voice.sampleRateHz, 48_000)
        XCTAssertEqual(voice.maxBitrateBps, 128_000)
        XCTAssertFalse(voice.stereo)
        XCTAssertTrue(voice.dtx)
        XCTAssertFalse(voice.disableDTX)
        XCTAssertTrue(voice.red)
        XCTAssertTrue(voice.inBandFEC)
        XCTAssertTrue(voice.recommendedAEC)
        XCTAssertTrue(voice.recommendedNS)
        XCTAssertTrue(voice.recommendedAGC)
        XCTAssertEqual(voice.noiseCancellationMode, .webrtcNS)

        let low = ChannelAudioProfile.lowBandwidth.preset
        XCTAssertEqual(low.maxBitrateBps, 12_000)
        XCTAssertFalse(low.stereo)
        XCTAssertTrue(low.dtx)
        XCTAssertTrue(low.red)

        let music = ChannelAudioProfile.musicHiFi.preset
        XCTAssertEqual(music.sampleRateHz, 48_000)
        XCTAssertEqual(music.maxBitrateBps, 256_000)
        XCTAssertLessThanOrEqual(music.maxBitrateBps, AudioProfilePreset.maxOpusBitrateBps)
        XCTAssertTrue(music.stereo)
        XCTAssertFalse(music.dtx)
        XCTAssertTrue(music.disableDTX)
        XCTAssertTrue(music.red)
        XCTAssertTrue(music.inBandFEC)
        XCTAssertFalse(music.recommendedAEC)
        XCTAssertFalse(music.recommendedNS)
        XCTAssertFalse(music.recommendedAGC)
        XCTAssertEqual(music.noiseCancellationMode, .none)

        XCTAssertTrue(AudioProcessingConfig.preset(.musicHiFi).isDAWSafe)
        XCTAssertFalse(AudioProcessingConfig.preset(.musicHiFi).effectivePostVADAGC)
        XCTAssertFalse(AudioProcessingConfig.preset(.voice).isDAWSafe)
        XCTAssertTrue(AudioProcessingConfig.preset(.voice).effectivePostVADAGC)
        XCTAssertTrue(AudioProcessingConfig.preset(.lowBandwidth).effectivePostVADAGC)
        XCTAssertFalse(AudioProcessingConfig(profile: .musicHiFi, autoGainControl: true).effectivePostVADAGC)
    }

    func testBackwardCompatibleJSONDecoding() throws {
        let decoder = JSONDecoder()

        let legacyChannelJSON = Data("""
        {
          "id": "root",
          "parent_id": null,
          "name": "Root",
          "description": "Default",
          "position": 0,
          "max_users": 0,
          "room_name": "mumbo-root",
          "created_at": "2026-12-24T12:00:00Z"
        }
        """.utf8)
        let legacyChannel = try decoder.decode(MumboChannel.self, from: legacyChannelJSON)
        XCTAssertNil(legacyChannel.audioProfile)
        XCTAssertEqual(legacyChannel.effectiveAudioProfile, .voice)

        let musicTokenJSON = Data("""
        {
          "url": "ws://localhost:7880",
          "token": "tok",
          "channel_id": "studio",
          "room_name": "mumbo-studio",
          "identity": "alice",
          "display_name": "Alice",
          "audio_profile": "music_hifi",
          "audio_preset": {
            "profile": "music_hifi",
            "max_bitrate_bps": 256000,
            "stereo": true,
            "dtx": false,
            "red": true,
            "in_band_fec": true,
            "sample_rate_hz": 48000,
            "recommended_aec": false,
            "recommended_ns": false,
            "recommended_agc": false,
            "noise_cancellation_mode": "none"
          },
          "expires_at": "2026-12-24T14:00:00Z"
        }
        """.utf8)
        let token = try decoder.decode(JoinTokenResponse.self, from: musicTokenJSON)
        XCTAssertEqual(token.effectiveAudioProfile, .musicHiFi)
        XCTAssertEqual(token.audioPreset?.disableDTX, true)
        XCTAssertEqual(token.audioPreset?.stereo, true)
    }

    func testProcessingConfigClampingAndNoiseCancellationBoundary() {
        let clamped = AudioProcessingConfig(maxBitrateBps: 999_999)
        XCTAssertEqual(clamped.maxBitrateBps, AudioProfilePreset.maxOpusBitrateBps)

        let lowClamped = AudioProcessingConfig(maxBitrateBps: 1_000)
        XCTAssertEqual(lowClamped.maxBitrateBps, AudioProfilePreset.minOpusBitrateBps)

        let pluginConfig = AudioProcessingConfig.preset(.voice, noiseCancellationMode: .pluginOptional)
        XCTAssertFalse(pluginConfig.effectiveWebRTCNoiseSuppression)

        let webrtcOnMusic = AudioProcessingConfig.preset(.musicHiFi, noiseCancellationMode: .webrtcNS)
        XCTAssertTrue(webrtcOnMusic.effectiveWebRTCNoiseSuppression)
        XCTAssertFalse(webrtcOnMusic.isDAWSafe)

        XCTAssertTrue(NoiseCancellationCapabilities.ossDefault.supportsWebRTCNS)
        XCTAssertTrue(NoiseCancellationCapabilities.ossDefault.supportsCustomPlugin)
        XCTAssertFalse(NoiseCancellationCapabilities.ossDefault.supportsKrispCloudNC)
        XCTAssertTrue(NoiseCancellationCapabilities.krispCloudOnlyNotice.contains("Cloud-only"))

        let noop = NoOpNoiseCancellationProvider()
        XCTAssertFalse(noop.isCloudOnly)
        XCTAssertTrue(noop.isAvailable)
    }

    @MainActor
    func testMockVoiceTransportLifecycleAndConfigResolution() async throws {
        let transport = MockVoiceTransport()

        // Changing audio profile or NC provider while disconnected must NOT activate mic capture.
        try await transport.setAudioProcessingConfig(.preset(.musicHiFi))
        await transport.setNoiseCancellationProvider(
            StubNoiseCancellationProvider(providerID: "krisp", isCloudOnly: true, isAvailable: false)
        )
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
        XCTAssertNil(transport.noiseCancellationProvider)
        XCTAssertEqual(transport.audioProcessingConfig.profile, .musicHiFi)

        let ossPlugin = StubNoiseCancellationProvider(providerID: "rnnoise.local", isCloudOnly: false, isAvailable: true)
        await transport.setNoiseCancellationProvider(ossPlugin)
        XCTAssertEqual(transport.noiseCancellationProvider?.providerID, "rnnoise.local")
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)

        let token = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "tok",
            channelID: "low",
            roomName: "mumbo-low",
            identity: "alice",
            displayName: "Alice",
            audioProfile: .lowBandwidth,
            expiresAt: "2026-12-24T14:00:00Z"
        )
        try await transport.connect(using: token)
        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 1)
        XCTAssertEqual(transport.audioProcessingConfig.profile, .lowBandwidth)
        XCTAssertEqual(transport.audioProcessingConfig.maxBitrateBps, 12_000)
        XCTAssertTrue(transport.audioProcessingConfig.dtx)
    }

    func testLowBandwidthCannotBeRelaxedByServerPresetOrUserPreferences() {
        let oversized = AudioProfilePreset(
            profile: .lowBandwidth, maxBitrateBps: 128_000, stereo: false, dtx: true, red: true,
            recommendedAEC: true, recommendedNS: true, recommendedAGC: true, noiseCancellationMode: .webrtcNS
        )
        XCTAssertEqual(oversized.policyMaxBitrateBps, 12_000)
        let preferences = UserAudioQualityPreferences(targetBitrateBps: 320_000, hiResAudioEnabled: true)
        for preset in [oversized, ChannelAudioProfile.voice.preset] {
            let token = JoinTokenResponse(
                url: "ws://localhost:7880", token: "tok", channelID: "low", roomName: "mumbo-low",
                identity: "alice", displayName: "Alice", audioProfile: .lowBandwidth,
                audioPreset: preset, expiresAt: "2026-12-24T14:00:00Z"
            )
            let previous = AudioProcessingConfig.preset(.musicHiFi)
            let base = previous.resolved(for: token)
            XCTAssertEqual(base.profile, .lowBandwidth)
            XCTAssertEqual(base.maxBitrateBps, 12_000)
            XCTAssertEqual(previous.resolved(for: token, userPreferences: preferences).maxBitrateBps, 12_000)
            XCTAssertEqual(base.applyingUserPreferences(preferences, policyCeilingBps: 128_000).maxBitrateBps, 12_000)
        }
    }

    func testUserAudioQualityPreferencesHiResCeilingAndRepublish() {
        let baseVoice = AudioProcessingConfig.preset(.voice)
        XCTAssertEqual(baseVoice.maxBitrateBps, 128_000)
        XCTAssertTrue(baseVoice.inBandFEC)

        // Clamp user target bitrate to valid Opus range [12_000, 510_000].
        let ultraHigh = baseVoice.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 900_000, hiResAudioEnabled: false, voiceProcessingEnabled: true)
        )
        XCTAssertEqual(ultraHigh.maxBitrateBps, 510_000)
        XCTAssertTrue(baseVoice.requiresRepublish(comparedTo: ultraHigh))

        let tooLow = baseVoice.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 4_000, hiResAudioEnabled: false, voiceProcessingEnabled: true)
        )
        XCTAssertEqual(tooLow.maxBitrateBps, 12_000)

        // Respect low_bandwidth channel policy ceiling.
        let lowBase = AudioProcessingConfig.preset(.lowBandwidth)
        let capped = lowBase.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 320_000, hiResAudioEnabled: true, voiceProcessingEnabled: true),
            policyCeilingBps: ChannelAudioProfile.lowBandwidth.policyMaxBitrateBps
        )
        XCTAssertEqual(capped.maxBitrateBps, 12_000)
        XCTAssertTrue(capped.stereo)
        XCTAssertFalse(capped.dtx)
        XCTAssertTrue(capped.disableDTX)
        XCTAssertTrue(capped.red)
        XCTAssertTrue(capped.inBandFEC)
        XCTAssertFalse(capped.echoCancellation)
        XCTAssertFalse(capped.noiseSuppression)
        XCTAssertFalse(capped.autoGainControl)
        XCTAssertEqual(capped.noiseCancellationMode, .none)

        // Respect tighter server-supplied preset ceiling lower than profile default.
        let customPreset = AudioProfilePreset(
            profile: .voice,
            maxBitrateBps: 64_000,
            stereo: false,
            dtx: true,
            red: true,
            inBandFEC: true,
            sampleRateHz: 48_000,
            recommendedAEC: true,
            recommendedNS: true,
            recommendedAGC: true,
            noiseCancellationMode: .webrtcNS
        )
        XCTAssertEqual(customPreset.policyMaxBitrateBps, 64_000)
        let serverCapped = AudioProcessingConfig.from(preset: customPreset).applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 256_000),
            policyCeilingBps: customPreset.policyMaxBitrateBps
        )
        XCTAssertEqual(serverCapped.maxBitrateBps, 64_000)

        // Hi-Res Audio enables stereo, disables DTX, enables RED/in-band FEC, bypasses AEC/NS/AGC.
        let hiRes = baseVoice.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 320_000, hiResAudioEnabled: true, voiceProcessingEnabled: true)
        )
        XCTAssertEqual(hiRes.maxBitrateBps, 320_000)
        XCTAssertTrue(hiRes.stereo)
        XCTAssertFalse(hiRes.dtx)
        XCTAssertTrue(hiRes.disableDTX)
        XCTAssertTrue(hiRes.red)
        XCTAssertTrue(hiRes.inBandFEC)
        XCTAssertFalse(hiRes.echoCancellation)
        XCTAssertFalse(hiRes.noiseSuppression)
        XCTAssertFalse(hiRes.autoGainControl)
        XCTAssertEqual(hiRes.noiseCancellationMode, .none)
        XCTAssertTrue(hiRes.isDAWSafe)

        // Toggling stereo or inBandFEC alone requires republish.
        var stereoOnly = baseVoice
        stereoOnly.stereo = true
        XCTAssertTrue(baseVoice.requiresRepublish(comparedTo: stereoOnly))
        var fecOnly = baseVoice
        fecOnly.inBandFEC = false
        XCTAssertTrue(baseVoice.requiresRepublish(comparedTo: fecOnly))

        // voiceProcessingEnabled=false bypasses AEC/NS/AGC while preserving pluginOptional NC mode.
        let pluginBase = AudioProcessingConfig.preset(.voice, noiseCancellationMode: .pluginOptional)
        let vpOff = pluginBase.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 128_000, hiResAudioEnabled: false, voiceProcessingEnabled: false)
        )
        XCTAssertFalse(vpOff.echoCancellation)
        XCTAssertFalse(vpOff.noiseSuppression)
        XCTAssertFalse(vpOff.autoGainControl)
        XCTAssertEqual(vpOff.noiseCancellationMode, .pluginOptional)
    }

    func testAudioProcessingConfigDecodesLegacyJSONWithoutInBandFEC() throws {
        let legacyJSON = Data("""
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
        """.utf8)
        let decoded = try JSONDecoder().decode(AudioProcessingConfig.self, from: legacyJSON)
        XCTAssertEqual(decoded.maxBitrateBps, 128_000)
        XCTAssertTrue(decoded.inBandFEC)
        XCTAssertEqual(
            decoded.preferNonDuckingVoiceMode,
            UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        )

        let legacyUserPrefsJSON = Data("""
        {
          "targetBitrateBps": 128000,
          "hiResAudioEnabled": false,
          "voiceProcessingEnabled": true
        }
        """.utf8)
        let decodedUserPrefs = try JSONDecoder().decode(
            UserAudioQualityPreferences.self,
            from: legacyUserPrefsJSON
        )
        XCTAssertEqual(
            decodedUserPrefs.preferNonDuckingVoiceMode,
            UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        )
    }

    @MainActor
    func testNonDuckingVoiceModePlatformDefaultsPersistenceAndBackendStatusTruthfulness() {
        #if os(macOS)
        XCTAssertTrue(UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode)
        XCTAssertTrue(UserAudioQualityPreferences.default.preferNonDuckingVoiceMode)
        XCTAssertTrue(AudioProcessingConfig.preset(.voice).preferNonDuckingVoiceMode)
        #else
        XCTAssertFalse(UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode)
        XCTAssertFalse(UserAudioQualityPreferences.default.preferNonDuckingVoiceMode)
        XCTAssertFalse(AudioProcessingConfig.preset(.voice).preferNonDuckingVoiceMode)
        #endif

        let suiteName = "com.mumbo.non-ducking-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(
            prefs.nonDuckingVoiceModeEnabled,
            UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        )
        XCTAssertEqual(
            prefs.audioQualityPreferences.preferNonDuckingVoiceMode,
            UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        )

        prefs.nonDuckingVoiceModeEnabled = false
        XCTAssertFalse(prefs.audioQualityPreferences.preferNonDuckingVoiceMode)
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(reloaded.nonDuckingVoiceModeEnabled)

        var customBase = AudioProcessingConfig.preset(.voice)
        customBase.preferNonDuckingVoiceMode = false
        let token = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "tok",
            channelID: "voice",
            roomName: "mumbo-voice",
            identity: "alice",
            displayName: "Alice",
            audioProfile: .voice,
            expiresAt: "2026-12-24T14:00:00Z"
        )
        XCTAssertFalse(customBase.resolved(for: token).preferNonDuckingVoiceMode)
        XCTAssertTrue(
            customBase.resolved(
                for: token,
                userPreferences: UserAudioQualityPreferences(preferNonDuckingVoiceMode: true)
            ).preferNonDuckingVoiceMode
        )

        let softwareStatus = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: false,
            echoCancellation: .software,
            noiseSuppression: .software,
            autoGainControl: .disabled,
            highpassFilter: .disabled,
            isPlatformVPIOActive: false,
            isPlatformVPIOBypassed: false
        )
        XCTAssertFalse(softwareStatus.usesPlatformVPIO)
        XCTAssertEqual(softwareStatus.resolvedSummary, .softwareAEC3)

        let activeVPIOStatus = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: false,
            echoCancellation: .software,
            noiseSuppression: .software,
            autoGainControl: .disabled,
            highpassFilter: .disabled,
            isPlatformVPIOActive: true,
            isPlatformVPIOBypassed: false
        )
        XCTAssertTrue(activeVPIOStatus.usesPlatformVPIO)
        XCTAssertEqual(activeVPIOStatus.resolvedSummary, .platformVPIO)

        let hybridStatus = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: true,
            echoCancellation: .softwareAndPlatform,
            noiseSuppression: .platform,
            autoGainControl: .disabled,
            highpassFilter: .disabled,
            isPlatformVPIOActive: true,
            isPlatformVPIOBypassed: false
        )
        XCTAssertTrue(hybridStatus.usesPlatformVPIO)
        XCTAssertEqual(hybridStatus.resolvedSummary, .hybridSoftwareAndPlatform)

        let bypassedStatus = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: false,
            echoCancellation: .disabled,
            noiseSuppression: .disabled,
            autoGainControl: .disabled,
            highpassFilter: .disabled
        )
        XCTAssertEqual(bypassedStatus.resolvedSummary, .bypassed)
    }

    @MainActor
    func testSessionStorePreservesNonDuckingOptOutAcrossQualityChangesAndPublishesBackendStatus() {
        let suiteName = "com.mumbo.session-non-ducking.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs
        )

        var objectWillChangeCount = 0
        let cancellable = store.objectWillChange.sink { _ in
            objectWillChangeCount += 1
        }
        defer { cancellable.cancel() }

        // User explicitly opts into Apple system VPIO (disables non-ducking mode).
        prefs.nonDuckingVoiceModeEnabled = false
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)
        XCTAssertFalse(transport.audioProcessingConfig.preferNonDuckingVoiceMode)

        // Changing bitrate, Hi-Res, EC/NS, or enhancement tier MUST preserve VPIO opt-in and tier.
        prefs.audioBitrateBps = 192_000
        XCTAssertEqual(transport.lastAudioQualityPreferences?.targetBitrateBps, 192_000)
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)

        prefs.hiResAudioEnabled = true
        XCTAssertEqual(transport.lastAudioQualityPreferences?.hiResAudioEnabled, true)
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)

        prefs.hiResAudioEnabled = false
        prefs.voiceProcessingEnabled = false
        XCTAssertEqual(transport.lastAudioQualityPreferences?.voiceProcessingEnabled, false)
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)

        prefs.voiceProcessingEnabled = true
        prefs.voiceEnhancementTier = .studioAI
        XCTAssertEqual(transport.lastAudioQualityPreferences?.voiceEnhancementTier, .studioAI)
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)

        prefs.audioBitrateBps = 256_000
        XCTAssertEqual(transport.lastAudioQualityPreferences?.voiceEnhancementTier, .studioAI)
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, false)

        // Toggling back to non-ducking mode forwards immediately without PreferencesView mounted.
        prefs.nonDuckingVoiceModeEnabled = true
        XCTAssertEqual(transport.lastAudioQualityPreferences?.preferNonDuckingVoiceMode, true)
        XCTAssertTrue(transport.audioProcessingConfig.preferNonDuckingVoiceMode)

        // Reactive audioProcessingBackendStatus sync from transport onStateChange.
        XCTAssertNil(store.audioProcessingBackendStatus)
        let beforeStatusCount = objectWillChangeCount
        let vpioStatus = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: true,
            echoCancellation: .platform,
            noiseSuppression: .platform,
            isPlatformVPIOActive: true
        )
        transport.audioProcessingBackendStatus = vpioStatus
        XCTAssertEqual(store.audioProcessingBackendStatus, vpioStatus)
        XCTAssertGreaterThan(objectWillChangeCount, beforeStatusCount)

        let beforeClearCount = objectWillChangeCount
        transport.audioProcessingBackendStatus = nil
        XCTAssertNil(store.audioProcessingBackendStatus)
        XCTAssertGreaterThan(objectWillChangeCount, beforeClearCount)
    }

    @MainActor
    func testAudioRepublishCoordinatorRapidABASwitchNeverLeavesMicDisabled() async {
        let coordinator = AudioRepublishCoordinator()
        let configA = AudioProcessingConfig.preset(.voice)
        let configB = configA.applyingUserPreferences(
            UserAudioQualityPreferences(targetBitrateBps: 320_000, hiResAudioEnabled: true)
        )
        coordinator.markPublished(configA)

        var micEnabled = true
        var events: [String] = []
        var disableCallCount = 0
        var enteredFirstDisable = false
        var firstDisableEnteredContinuation: CheckedContinuation<Void, Never>?
        var releaseFirstDisableContinuation: CheckedContinuation<Void, Never>?

        // Task 1: A -> B, suspends inside disableMicrophone().
        coordinator.enqueue { expectedGen in
            try? await coordinator.republishIfNeeded(
                target: configB,
                expectedGeneration: expectedGen,
                canPublish: { true },
                disableMicrophone: {
                    disableCallCount += 1
                    micEnabled = false
                    events.append("disable-\(disableCallCount)")
                    if disableCallCount == 1 {
                        enteredFirstDisable = true
                        firstDisableEnteredContinuation?.resume()
                        firstDisableEnteredContinuation = nil
                        await withCheckedContinuation { cont in
                            releaseFirstDisableContinuation = cont
                        }
                    }
                },
                enableMicrophone: { cfg in
                    micEnabled = true
                    events.append("enable-\(cfg.maxBitrateBps)")
                }
            )
        }

        // Wait until Task 1 has invalidated lastPublishedConfig and entered disableMicrophone().
        if !enteredFirstDisable {
            await withCheckedContinuation { cont in
                firstDisableEnteredContinuation = cont
            }
        }
        XCTAssertNil(coordinator.lastPublishedConfig)
        XCTAssertFalse(micEnabled)

        // Task 2: B -> A while Task 1 is suspended.
        let task2 = coordinator.enqueue { expectedGen in
            try? await coordinator.republishIfNeeded(
                target: configA,
                expectedGeneration: expectedGen,
                canPublish: { true },
                disableMicrophone: {
                    disableCallCount += 1
                    micEnabled = false
                    events.append("disable-\(disableCallCount)")
                },
                enableMicrophone: { cfg in
                    micEnabled = true
                    events.append("enable-\(cfg.maxBitrateBps)")
                }
            )
        }

        // Release Task 1; it must abort without enabling B, and Task 2 must restore A.
        releaseFirstDisableContinuation?.resume()
        await task2.value

        XCTAssertTrue(micEnabled)
        XCTAssertEqual(coordinator.lastPublishedConfig, configA)
        XCTAssertEqual(events, ["disable-1", "disable-2", "enable-128000"])
    }

    @MainActor
    func testAudioRepublishCoordinatorInvalidatesOnErrorAndMute() async {
        struct SyntheticError: Error {}
        let coordinator = AudioRepublishCoordinator()
        let configA = AudioProcessingConfig.preset(.voice)
        let configB = AudioProcessingConfig.preset(.musicHiFi)
        var micEnabled = true
        var canPublish = true

        // Error during disable clears lastPublishedConfig so retry runs.
        coordinator.markPublished(configA)
        do {
            try await coordinator.republishIfNeeded(
                target: configB,
                expectedGeneration: nil,
                canPublish: { canPublish },
                disableMicrophone: {
                    micEnabled = false
                    throw SyntheticError()
                },
                enableMicrophone: { _ in micEnabled = true }
            )
            XCTFail("expected SyntheticError")
        } catch is SyntheticError {
            XCTAssertNil(coordinator.lastPublishedConfig)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Retrying configA after failed disable must re-enable the microphone.
        try? await coordinator.republishIfNeeded(
            target: configA,
            expectedGeneration: nil,
            canPublish: { canPublish },
            disableMicrophone: { micEnabled = false },
            enableMicrophone: { _ in micEnabled = true }
        )
        XCTAssertTrue(micEnabled)
        XCTAssertEqual(coordinator.lastPublishedConfig, configA)

        // Error during enable also leaves lastPublishedConfig nil.
        do {
            try await coordinator.republishIfNeeded(
                target: configB,
                expectedGeneration: nil,
                canPublish: { canPublish },
                disableMicrophone: { micEnabled = false },
                enableMicrophone: { _ in throw SyntheticError() }
            )
            XCTFail("expected SyntheticError")
        } catch is SyntheticError {
            XCTAssertNil(coordinator.lastPublishedConfig)
            XCTAssertFalse(micEnabled)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // If user mutes or disconnects mid-disable, enableMicrophone is not called.
        coordinator.markPublished(configA)
        var enableCalled = false
        try? await coordinator.republishIfNeeded(
            target: configB,
            expectedGeneration: nil,
            canPublish: { canPublish },
            disableMicrophone: {
                micEnabled = false
                canPublish = false
            },
            enableMicrophone: { _ in
                enableCalled = true
                micEnabled = true
            }
        )
        XCTAssertFalse(enableCalled)
        XCTAssertFalse(micEnabled)
        XCTAssertNil(coordinator.lastPublishedConfig)
    }
}
