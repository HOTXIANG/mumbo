import LiveKit
import MumboCore
import XCTest
@testable import MumboLiveKit

final class LiveKitAudioProfileMapperTests: XCTestCase {
    func testMakeCaptureOptionsUnconditionallyDisablesPreVADAutoGainControl() {
        let profiles: [ChannelAudioProfile] = [.voice, .lowBandwidth, .musicHiFi]
        for profile in profiles {
            let config = AudioProcessingConfig.preset(profile)
            let captureOptions = LiveKitAudioProfileMapper.makeCaptureOptions(from: config)
            XCTAssertFalse(
                captureOptions.autoGainControl,
                "Expected pre-VAD capture autoGainControl to be false for \(profile)"
            )
            let processingOptions = LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: config)
            XCTAssertFalse(
                processingOptions.autoGainControl,
                "Expected pre-VAD AudioProcessingOptions autoGainControl to be false for \(profile)"
            )
        }

        // Even when the caller explicitly requests Mumbo's post-VAD AGC, WebRTC pre-VAD AGC stays false.
        let forcedOn = AudioProcessingConfig(
            profile: .voice,
            echoCancellation: true,
            noiseSuppression: true,
            autoGainControl: true
        )
        XCTAssertTrue(forcedOn.effectivePostVADAGC)
        XCTAssertFalse(LiveKitAudioProfileMapper.makeCaptureOptions(from: forcedOn).autoGainControl)
        XCTAssertFalse(LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: forcedOn).autoGainControl)

        // Room options inherit the disabled pre-VAD capture AGC.
        let roomOptions = LiveKitAudioProfileMapper.makeRoomOptions(from: forcedOn)
        XCTAssertFalse(roomOptions.defaultAudioCaptureOptions.autoGainControl)
    }

    func testMusicHiFiBypassesEffectivePostVADAGC() {
        let musicPreset = AudioProcessingConfig.preset(.musicHiFi)
        XCTAssertFalse(musicPreset.autoGainControl)
        XCTAssertFalse(musicPreset.effectivePostVADAGC)

        let musicWithAGCOverride = AudioProcessingConfig(
            profile: .musicHiFi,
            noiseCancellationMode: .none,
            echoCancellation: false,
            noiseSuppression: false,
            autoGainControl: true,
            maxBitrateBps: 256_000,
            stereo: true,
            dtx: false,
            red: true
        )
        XCTAssertFalse(musicWithAGCOverride.effectivePostVADAGC)
    }
}
