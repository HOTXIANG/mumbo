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

    func testOnlySpeechMicrophoneUsesThePendingUplinkLimit() {
        var uplink = MicrophoneUplinkPolicy()
        for index in 1...3 {
            let time = Double(index) * 2_000_000
            uplink.observe(
                .init(
                    streamID: "mic", sent: UInt64(index * 100), polledAtUs: time, receivedAtUs: time,
                    loss: index == 1 ? 0 : 0.1, rttSeconds: index == 1 ? 0.05 : 0.15
                ),
                ceiling: 128_000, nowNs: UInt64(index)
            )
        }
        uplink.beginPublication(samePath: true)
        func publish(_ config: AudioProcessingConfig, ceiling: Int? = nil) -> AudioPublishOptions {
            LiveKitAudioProfileMapper.makeMicrophonePublishOptions(
                from: config, policyCeilingBps: ceiling, uplink: uplink, nowNs: 4
            )
        }
        let speech = AudioProcessingConfig.preset(.voice)
        let limited = publish(speech)
        XCTAssertEqual(limited.encoding?.maxBitrate, 64_000)
        XCTAssertEqual(limited.red, speech.red)
        XCTAssertEqual(limited.dtx, speech.dtx)
        XCTAssertEqual(publish(speech, ceiling: 48_000).encoding?.maxBitrate, 48_000)
        let low = AudioProcessingConfig(profile: .lowBandwidth, maxBitrateBps: 96_000)
        XCTAssertEqual(publish(low, ceiling: 96_000).encoding?.maxBitrate, 12_000)
        XCTAssertEqual(publish(.preset(.musicHiFi)).encoding?.maxBitrate, 256_000)
        XCTAssertEqual(publish(.preset(.musicHiFi), ceiling: 96_000).encoding?.maxBitrate, 96_000)
        let hiRes = speech.applyingUserPreferences(.init(targetBitrateBps: 192_000, hiResAudioEnabled: true))
        XCTAssertEqual(publish(hiRes).encoding?.maxBitrate, 192_000)
        let roomOptions = LiveKitAudioProfileMapper.makeRoomOptions(from: speech)
        XCTAssertEqual(roomOptions.defaultAudioPublishOptions.encoding?.maxBitrate, 128_000)
        XCTAssertEqual(speech.maxBitrateBps, 128_000)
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

    func testNonDuckingModeMapsToSoftwareWhileAllowingPlatformMapsToAutomatic() {
        var nonDuckingVoice = AudioProcessingConfig.preset(.voice)
        nonDuckingVoice.preferNonDuckingVoiceMode = true
        nonDuckingVoice.highpassFilter = true

        let swProcessing = LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: nonDuckingVoice)
        XCTAssertEqual(swProcessing.echoCancellationMode, .software)
        XCTAssertEqual(swProcessing.noiseSuppressionMode, .software)
        XCTAssertEqual(swProcessing.autoGainControlMode, .software)
        XCTAssertEqual(swProcessing.highpassFilterMode, .software)
        XCTAssertFalse(swProcessing.autoGainControl)

        let swCapture = LiveKitAudioProfileMapper.makeCaptureOptions(from: nonDuckingVoice)
        XCTAssertEqual(swCapture.echoCancellationMode, .software)
        XCTAssertEqual(swCapture.noiseSuppressionMode, .software)
        XCTAssertEqual(swCapture.autoGainControlMode, .software)
        XCTAssertEqual(swCapture.highpassFilterMode, .software)
        XCTAssertFalse(swCapture.autoGainControl)

        let swHybrid = LiveKitAudioProfileMapper.makeHybridVPIOCaptureOptions(from: nonDuckingVoice)
        XCTAssertEqual(swHybrid.echoCancellationMode, .software)
        XCTAssertEqual(swHybrid.noiseSuppressionMode, .software)
        XCTAssertEqual(swHybrid.autoGainControlMode, .software)
        XCTAssertEqual(swHybrid.highpassFilterMode, .software)
        XCTAssertFalse(swHybrid.autoGainControl)

        let swRoom = LiveKitAudioProfileMapper.makeRoomOptions(from: nonDuckingVoice)
        XCTAssertEqual(swRoom.defaultAudioCaptureOptions.echoCancellationMode, .software)
        XCTAssertEqual(swRoom.defaultAudioCaptureOptions.noiseSuppressionMode, .software)
        XCTAssertFalse(swRoom.defaultAudioCaptureOptions.autoGainControl)

        // Hi-Res / music_hifi keeps AEC/NS/AGC disabled even in non-ducking mode.
        var musicNonDucking = AudioProcessingConfig.preset(.musicHiFi)
        musicNonDucking.preferNonDuckingVoiceMode = true
        let musicCapture = LiveKitAudioProfileMapper.makeCaptureOptions(from: musicNonDucking)
        XCTAssertFalse(musicCapture.echoCancellation)
        XCTAssertFalse(musicCapture.noiseSuppression)
        XCTAssertFalse(musicCapture.autoGainControl)
        XCTAssertEqual(musicCapture.echoCancellationMode, .software)

        // Explicit opt-in to Apple system VPIO emits .automatic modes.
        var vpioVoice = nonDuckingVoice
        vpioVoice.preferNonDuckingVoiceMode = false

        let autoProcessing = LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: vpioVoice)
        XCTAssertEqual(autoProcessing.echoCancellationMode, .automatic)
        XCTAssertEqual(autoProcessing.noiseSuppressionMode, .automatic)
        XCTAssertEqual(autoProcessing.autoGainControlMode, .automatic)
        XCTAssertEqual(autoProcessing.highpassFilterMode, .automatic)
        XCTAssertFalse(autoProcessing.autoGainControl)

        let autoCapture = LiveKitAudioProfileMapper.makeCaptureOptions(from: vpioVoice)
        XCTAssertEqual(autoCapture.echoCancellationMode, .automatic)
        XCTAssertEqual(autoCapture.noiseSuppressionMode, .automatic)
        XCTAssertEqual(autoCapture.autoGainControlMode, .automatic)
        XCTAssertEqual(autoCapture.highpassFilterMode, .automatic)
        XCTAssertFalse(autoCapture.autoGainControl)

        let autoHybrid = LiveKitAudioProfileMapper.makeHybridVPIOCaptureOptions(from: vpioVoice)
        XCTAssertEqual(autoHybrid.echoCancellationMode, .automatic)
        XCTAssertEqual(autoHybrid.noiseSuppressionMode, .automatic)
        XCTAssertEqual(autoHybrid.autoGainControlMode, .automatic)
        XCTAssertEqual(autoHybrid.highpassFilterMode, .automatic)
        XCTAssertFalse(autoHybrid.autoGainControl)
    }
}
