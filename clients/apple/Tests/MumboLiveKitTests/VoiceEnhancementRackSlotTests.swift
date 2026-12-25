import Foundation
import LiveKit
import MumboCore
import XCTest
@testable import MumboLiveKit

private final class StubNeuralProvider: NoiseCancellationProvider, @unchecked Sendable {
    let providerID = "mumbo.test.neural"
    let displayName = "Stub Neural 3A"
    let isCloudOnly = false
    let isAvailable = true

    private let lock = NSLock()
    private var _processCallCount = 0
    private let gainFactor: Float

    init(gainFactor: Float = 0.5) {
        self.gainFactor = gainFactor
    }

    var processCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _processCallCount
    }

    func prepare(sampleRateHz: Int, channels: Int) throws {}

    func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) {
        lock.lock()
        _processCallCount += 1
        lock.unlock()
        for ch in 0..<channelCount {
            let ptr = channels[ch]
            for i in 0..<frameCount {
                ptr[i] *= gainFactor
            }
        }
    }

    func reset() {}
}

final class VoiceEnhancementRackSlotTests: XCTestCase {
    func testLockFreeSlotSwapAndRTFOverBudgetDegradationCallback() {
        let slot = MumboVoiceEnhancementSlot(rtfThreshold: 0.5, overBudgetHopsToDegrade: 3)
        let provider = StubNeuralProvider(gainFactor: 0.5)

        let lock = NSLock()
        var reportedStates: [VoiceEnhancementRuntimeState] = []
        slot.setRuntimeStateHandler { state in
            lock.lock()
            reportedStates.append(state)
            lock.unlock()
        }

        let initial = slot.updateConfiguration(
            configuredTier: .studioAI,
            profile: .voice,
            hiResAudioEnabled: false,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: false,
            provider: provider,
            hasRequiredModels: true,
            hasLocalVoiceprint: true
        )
        XCTAssertEqual(initial.activeTier, .studioAI)

        // Simulate 7 ms processing on a 10 ms (480 samples @ 48 kHz) frame budget -> RTF = 0.7 > 0.5.
        slot.setSimulatedProcessDurationNs(7_000_000)

        var buffer = Array(repeating: Float(10_000.0), count: 480)
        for _ in 0..<4 {
            buffer = Array(repeating: Float(10_000.0), count: 480)
            buffer.withUnsafeMutableBufferPointer { ptr in
                var chPtr = ptr.baseAddress!
                withUnsafePointer(to: &chPtr) { chList in
                    slot.processInPlace(
                        channels: chList,
                        channelCount: 1,
                        frameCount: 480,
                        sampleRateHz: 48_000,
                        targetSpeechProbability: 0.9
                    )
                }
            }
        }

        // First 3 hops ran provider and tripped RTF watchdog; 4th hop skipped provider in degraded fallback.
        XCTAssertEqual(provider.processCallCount, 3)

        let degradedState = slot.pollRuntimeState()
        XCTAssertTrue(degradedState.isDegraded)
        XCTAssertEqual(degradedState.activeTier, .standard)
        XCTAssertEqual(degradedState.fallbackReason, .rtfBudgetExceeded)
        XCTAssertGreaterThan(degradedState.rtfEstimate, 0.5)

        lock.lock()
        let sawDegradedCallback = reportedStates.contains { $0.fallbackReason == .rtfBudgetExceeded }
        lock.unlock()
        XCTAssertTrue(sawDegradedCallback)

        // Retry clears degraded latch so neural provider can run again.
        slot.setSimulatedProcessDurationNs(1_000_000) // RTF = 0.1
        slot.retryFromDegradedState()
        buffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 480,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 0.9
                )
            }
        }
        XCTAssertEqual(provider.processCallCount, 4)
        XCTAssertFalse(slot.currentRuntimeState().isDegraded)
    }

    func testHiResBypassSkipsNeuralProviderAndTargetSpeechAGC() {
        let slot = MumboVoiceEnhancementSlot()
        let provider = StubNeuralProvider(gainFactor: 0.25)

        let state = slot.updateConfiguration(
            configuredTier: .voiceIsolationProTSE,
            profile: .musicHiFi,
            hiResAudioEnabled: true,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: true,
            provider: provider
        )
        XCTAssertTrue(state.isBypassedForHiRes)
        XCTAssertEqual(state.activeTier, .off)
        XCTAssertTrue(slot.targetSpeechAGC.isBypassed)

        var buffer: [Float] = [12_000.0, -12_000.0, 8_000.0, -8_000.0]
        let original = buffer
        buffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 1.0
                )
            }
        }

        XCTAssertEqual(provider.processCallCount, 0)
        XCTAssertEqual(buffer, original)
    }

    func testHybridVPIOCaptureOptionsMappingPreservesPreVADAGCDisabledInvariant() {
        let studioConfig = AudioProcessingConfig.preset(.voice).applyingUserPreferences(
            UserAudioQualityPreferences(
                targetBitrateBps: 128_000,
                hiResAudioEnabled: false,
                voiceProcessingEnabled: true,
                voiceEnhancementTier: .studioAI
            )
        )
        let studioOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: studioConfig)
        XCTAssertTrue(studioOptions.echoCancellation)
        XCTAssertFalse(studioOptions.autoGainControl)
        XCTAssertFalse(studioOptions.noiseSuppression)

        let standardConfig = AudioProcessingConfig.preset(.voice)
        let standardOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: standardConfig)
        XCTAssertTrue(standardOptions.echoCancellation)
        XCTAssertFalse(standardOptions.autoGainControl)
        XCTAssertTrue(standardOptions.noiseSuppression)

        let musicConfig = AudioProcessingConfig.preset(.musicHiFi)
        let musicOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: musicConfig)
        XCTAssertFalse(musicOptions.echoCancellation)
        XCTAssertFalse(musicOptions.autoGainControl)
        XCTAssertFalse(musicOptions.noiseSuppression)
    }
}
