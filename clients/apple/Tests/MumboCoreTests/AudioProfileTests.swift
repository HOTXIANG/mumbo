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
        XCTAssertEqual(voice.maxBitrateBps, 32_000)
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
}
